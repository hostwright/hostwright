import Darwin
import CryptoKit
import Foundation
import Security
import XCTest
@testable import HostwrightCLI
@testable import HostwrightCluster
import HostwrightSecrets
@testable import HostwrightControl
@testable import HostwrightControlPlane
@testable import HostwrightControlSecurity
@testable import HostwrightControlTransport
@testable import HostwrightCommandTransport
@testable import HostwrightCore
@testable import HostwrightDaemon
@testable import HostwrightDaemonCore
@testable import HostwrightRuntime
@testable import HostwrightState

final class HostwrightDaemonControlServiceTests: XCTestCase {
  func testLifecycleIdentitySeparatesRequestsAndPreservesAuthenticatedRetries() throws {
    func identity(_ requestID: String, key: String? = nil, subject: String = "owner", operation: String = "up") throws -> String {
      try HostwrightDaemonControlService.lifecycleOperationIdentity(
        subjectID: subject,
        request: ControlRequestEnvelope(
          requestID: requestID, operation: operation, timeoutMilliseconds: 30_000,
          idempotencyKey: key
        )
      )
    }
    XCTAssertNotEqual(try identity("first"), try identity("second"))
    XCTAssertEqual(try identity("first", key: "same"), try identity("retry", key: "same"))
    XCTAssertNotEqual(try identity("same"), try identity("first", key: "same"))
    XCTAssertNotEqual(try identity("first", key: "same"), try identity("first", key: "same", subject: "other"))
    XCTAssertNotEqual(try identity("first", key: "same"), try identity("first", key: "same", operation: "down"))
  }

  func testSanitizedLocalControlFailurePreservesValidStateCodeAndMessage() {
    let response = LocalControlResponse(
      requestID: "sanitized-state-failure",
      operation: .status,
      success: false,
      exitCode: LocalControlExitCode.unavailable.rawValue,
      error: .object([
        "code": .string("HW-STATE-001"),
        "message": .string("The configured state store is unavailable."),
      ])
    )

    let failure = HostwrightDaemonControlService.sanitizedLocalControlFailure(response)

    XCTAssertEqual(failure.code, "HW-STATE-001")
    XCTAssertEqual(failure.message, "The configured state store is unavailable.")
    XCTAssertFalse(failure.message.isEmpty)
    XCTAssertLessThanOrEqual(failure.message.utf8.count, 256)
  }

  func testSanitizedLocalControlFailureFallsBackForInvalidCodeAndBoundsMessage() {
    let response = LocalControlResponse(
      requestID: "sanitized-invalid-failure",
      operation: .status,
      success: false,
      exitCode: LocalControlExitCode.executionFailed.rawValue,
      error: .object([
        "code": .string("state store unavailable"),
        "message": .string(String(repeating: "x", count: 1_024)),
      ])
    )

    let failure = HostwrightDaemonControlService.sanitizedLocalControlFailure(response)

    XCTAssertEqual(failure.code, "controlOperationFailed")
    XCTAssertFalse(failure.message.isEmpty)
    XCTAssertLessThanOrEqual(failure.message.utf8.count, 256)
  }

  func testStartCreatesPrivateSocketAndStopRemovesIt() throws {
    try withPrivateHome { home in
      let fixture = try makeService(home: home)
      let service = fixture.service
      try service.start()
      defer { service.stop() }

      var socket = stat()
      XCTAssertEqual(lstat(fixture.socketPath, &socket), 0)
      XCTAssertEqual(socket.st_mode & S_IFMT, S_IFSOCK)
      XCTAssertEqual(socket.st_mode & 0o7777, 0o600)
      XCTAssertEqual(socket.st_uid, geteuid())

      service.stop()
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.socketPath))
    }
  }

  func testAuthenticatedConnectionStartsWhenRuntimeExecutableIsUnavailable() throws {
    try withPrivateHome { home in
      let resolver = RuntimeExecutableResolver(path: home.path)
      XCTAssertNil(try resolver.resolveExecutable(named: "container"))
      let fixture = try makeService(
        home: home,
        runtimeAdapter: AppleContainerCLIAdapter(executableResolver: resolver)
      )
      try fixture.service.start()
      defer { fixture.service.stop() }

      let identity = try DarwinCurrentControlCodeIdentity.inspect()
      let client = PersistentControlClient(
        socketPath: fixture.socketPath,
        serverTrustPolicy: PersistentControlServerTrustPolicy(
          pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
        )
      )
      let session = try client.connectSession()
      session.close()
    }
  }

  func testExplicitStateAuthoritiesUseDistinctPrivateLedgersWithoutDefaultMetadata() throws {
    try withPrivateHome { home in
      let first = try makeService(home: home, explicitStateName: "authority-a.sqlite")
      let second = try makeService(home: home, explicitStateName: "authority-b.sqlite")
      XCTAssertEqual(
        URL(fileURLWithPath: first.statePath).deletingLastPathComponent(),
        URL(fileURLWithPath: second.statePath).deletingLastPathComponent()
      )
      let metadataPath = home
        .appendingPathComponent("Library/Application Support/Hostwright/metadata")
        .path
      XCTAssertFalse(FileManager.default.fileExists(atPath: metadataPath))

      try first.service.start()
      first.service.stop()
      try second.service.start()
      defer { second.service.stop() }

      let stateDirectory = URL(fileURLWithPath: first.statePath).deletingLastPathComponent()
      let ledgers = try FileManager.default.contentsOfDirectory(atPath: stateDirectory.path)
        .filter { $0.hasSuffix("-plugin-provider-workers-v1.jsonl") }
        .sorted()
      XCTAssertEqual(ledgers.count, 2)
      XCTAssertNotEqual(ledgers[0], ledgers[1])
      for ledgerName in ledgers {
        var ledger = stat()
        XCTAssertEqual(lstat(stateDirectory.appendingPathComponent(ledgerName).path, &ledger), 0)
        XCTAssertEqual(ledger.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(ledger.st_mode & 0o7777, 0o600)
        XCTAssertEqual(ledger.st_uid, geteuid())
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: metadataPath))
    }
  }

  func testStopIsSafeWhenRepeated() throws {
    try withPrivateHome { home in
      let fixture = try makeService(home: home)
      let service = fixture.service
      try service.start()

      service.stop()
      service.stop()

      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.socketPath))
    }
  }

  func testServiceCanRestartAfterOwnedSocketCleanup() throws {
    try withPrivateHome { home in
      let fixture = try makeService(home: home)
      let service = fixture.service
      try service.start()
      service.stop()
      try service.start()
      defer { service.stop() }

      var socket = stat()
      XCTAssertEqual(lstat(fixture.socketPath, &socket), 0)
      XCTAssertEqual(socket.st_mode & S_IFMT, S_IFSOCK)
      XCTAssertEqual(socket.st_mode & 0o7777, 0o600)
    }
  }

  func testAuthenticatedClientCanReconnectAfterServiceRestart() throws {
    try withPrivateHome { home in
      var stage = "fixture"
      do {
        let fixture = try makeService(home: home)
        let service = fixture.service
        let serverIdentity = try DarwinCurrentControlCodeIdentity.inspect()
        let client = PersistentControlClient(
          socketPath: fixture.socketPath,
          serverTrustPolicy: PersistentControlServerTrustPolicy(
            pinnedAdHocCodeDirectoryHashes: [serverIdentity.codeDirectoryHash]
          )
        )
        stage = "first-start"
        try service.start()
        stage = "first-connect"
        let first = try client.connectSession()
        first.close()

        stage = "first-stop"
        service.stop()
        stage = "second-start"
        try service.start()
        defer { service.stop() }
        stage = "second-connect"
        let second = try client.connectSession()
        second.close()
      } catch {
        XCTFail("authenticated reconnect stage \(stage) failed: \(error)")
      }
    }
  }

  func testAuthenticatedPersistentCapabilitiesWaitsForStateAccessFenceDuringSessionAndUnaryProcessing() throws {
    try withPrivateHome { home in
      let fixture = try makeService(home: home)
      try fixture.service.start()
      defer { fixture.service.stop() }

      let identity = try DarwinCurrentControlCodeIdentity.inspect()
      let client = PersistentControlClient(
        socketPath: fixture.socketPath,
        serverTrustPolicy: PersistentControlServerTrustPolicy(
          pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
        )
      )

      func holdAccessFenceForFourHundredMilliseconds() throws -> DispatchSemaphore {
        let descriptor = open(
          fixture.accessLockPath,
          O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
          S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else {
          let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
          close(descriptor)
          throw error
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
          let failure = errno
          guard (failure == EWOULDBLOCK || failure == EINTR), ContinuousClock.now < deadline else {
            close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
          }
          Thread.sleep(forTimeInterval: 0.01)
        }
        let released = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
          Thread.sleep(forTimeInterval: 0.400)
          _ = flock(descriptor, LOCK_UN)
          close(descriptor)
          released.signal()
        }
        return released
      }

      let authenticationRelease = try holdAccessFenceForFourHundredMilliseconds()
      defer { XCTAssertEqual(authenticationRelease.wait(timeout: .now() + 2), .success) }
      let authenticationStartedAt = Date()
      let session = try client.connectSession()
      defer { session.close() }
      XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(authenticationStartedAt), 0.350)

      let route = try CLIControlRoute.classify(arguments: ["capabilities", "--output", "json"])
      XCTAssertFalse(route.mutating)
      let request = ControlRequestEnvelope(
        requestID: "capabilities-state-access-fence",
        operation: route.operation,
        timeoutMilliseconds: 10_000,
        body: route.requestBody()
      )
      let unaryRelease = try holdAccessFenceForFourHundredMilliseconds()
      defer { XCTAssertEqual(unaryRelease.wait(timeout: .now() + 2), .success) }
      let unaryStartedAt = Date()
      let response = try session.send(request)
      XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(unaryStartedAt), 0.350)
      XCTAssertEqual(response.status, .completed)
      XCTAssertEqual(response.reasonCode, .completed)
      XCTAssertNotNil(response.result)
    }
  }

  func testStreamPreparationDispatchesBeforeUnaryCLIParsing() throws {
    try withPrivateHome { home in
      let fixture = try makeService(home: home)
      let service = fixture.service
      try service.start()
      defer { service.stop() }

      let identity = try DarwinCurrentControlCodeIdentity.inspect()
      let client = PersistentControlClient(
        socketPath: fixture.socketPath,
        serverTrustPolicy: PersistentControlServerTrustPolicy(
          pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
        )
      )
      let scope = CLIControlAuthorizationScope(
        projectIdentifier: HostwrightResourceUUID.legacy(
          kind: "project",
          identifier: "project-daemon-control-tests"
        ),
        resourceIdentifier: nil
      )
      let route = try CLIControlRoute.classify(arguments: [
        "events", "--state-db", fixture.statePath, "--project", "daemon-control-tests",
        "--watch", "--limit", "1", "--output", "json",
      ])
        .withWorkingDirectory(home.path)
        .withAuthorizationScope(scope)
      let request = ControlRequestEnvelope(
        requestID: "daemon-stream-prepare",
        operation: CLIControlStreamPreparationContract.operation,
        timeoutMilliseconds: 10_000,
        body: route.requestBody()
      )

      let response = try client.send(request)
      XCTAssertEqual(response.status, .completed)
      XCTAssertEqual(response.reasonCode, .completed)
      XCTAssertNotNil(response.result)
    }
  }

  func testNodeAddDeliversOnePrivateInvitationThroughAnAuthenticatedTerminal() throws {
    try withPrivateHome { home in
      let keychain = try makeClusterKeychain(in: home)
      defer { SecKeychainDelete(keychain) }
      let fixture = try makeService(home: home, role: .control, clusterKeychain: keychain)
      try fixture.service.start()
      defer { fixture.service.stop() }
      let client = try clusterControlClient(socketPath: fixture.socketPath)
      let initialized = try runClusterInitCLI(client: client, home: home, requestID: "node-add-init")
      XCTAssertEqual(initialized.exitCode, 0, initialized.standardError)
      let controlUUID = try XCTUnwrap(try clusterJSON(initialized)["controlNodeUUID"] as? String)
      let add = try CLIControlRoute.classify(arguments: [
        "node", "add", "worker-tty", "--address", "worker.local:8443",
      ]).withWorkingDirectory(home.path)
      XCTAssertTrue(add.mutating)
      let legacy = try client.send(ControlRequestEnvelope(
        protocolRevision: .scheduler, requestID: "node-add-legacy", operation: add.operation,
        timeoutMilliseconds: 10_000, idempotencyKey: "node-add-legacy", body: add.requestBody()
      ))
      XCTAssertEqual(legacy.reasonCode, .unsupportedProtocolRevision)
      XCTAssertEqual(legacy.error?.code, "clusterProtocolRevisionRequired")

      let transcript = try runNodeAddTerminalChild(socket: fixture.socketPath, home: home)
      let lines = transcript.split(whereSeparator: \.isNewline)
      let privateLines = lines.filter { $0.hasPrefix("hwjoin1.") }
      XCTAssertEqual(privateLines.count, 1)
      guard let tokenBytes = privateLines.first.map({ Data($0.utf8) }) else { return }
      let token = try ClusterEnrollmentToken(standardInput: tokenBytes)
      XCTAssertEqual(token.invitation.nodeName, "worker-tty")
      XCTAssertEqual(token.invitation.nodeAddress, "worker.local:8443")
      XCTAssertTrue(lines.contains("Invocation and replay succeeded"))

      let list = try runClusterCLI(
        ["node", "list", "--json"], client: client, home: home, requestID: "node-add-list"
      )
      XCTAssertEqual(list.exitCode, 0, list.standardError)
      let nodes = try XCTUnwrap(try clusterJSON(list)["nodes"] as? [[String: Any]])
      XCTAssertEqual(nodes.compactMap { ($0["nodeUUID"] as? String)?.lowercased() }, [controlUUID])
      XCTAssertEqual(nodes.compactMap { $0["role"] as? String }, ["control"])

      let show = try runClusterCLI(
        ["node", "show", controlUUID, "--json"], client: client, home: home, requestID: "node-add-show"
      )
      XCTAssertEqual(show.exitCode, 0, show.standardError)
      let control = try XCTUnwrap(try clusterJSON(show)["node"] as? [String: Any])
      XCTAssertEqual((control["nodeUUID"] as? String)?.lowercased(), controlUUID)
      XCTAssertEqual(control["role"] as? String, "control")
      let invitedWorker = try runClusterCLI(
        ["node", "show", "worker-tty", "--json"], client: client, home: home,
        requestID: "node-add-unenrolled-show"
      )
      XCTAssertNotEqual(invitedWorker.exitCode, 0)
      XCTAssertTrue(invitedWorker.standardError.contains("The selected cluster node was not found."))

      let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
      let tokenID = token.invitation.tokenID.uuidString.lowercased()
      let keys = try MacOSKeychainSecretStore(keychain: keychain).listMetadata()
      XCTAssertTrue(keys.contains { $0.itemID == token.invitation.tokenID })
      try store.withValidatedConnection(readOnly: true) { connection in
        XCTAssertEqual(try connection.query(
          "SELECT token_id, node_name, used_at_ms FROM cluster_join_tokens"
        ), [[tokenID, "worker-tty", nil]])
        let records = try connection.query(
          "SELECT response_json FROM control_requests WHERE request_id = 'node-add-protected-tty'"
        )
        XCTAssertEqual(records.count, 1)
        let response = try XCTUnwrap(records.first?.first ?? nil)
        XCTAssertTrue(response.contains("Invitation for worker-tty"))
        XCTAssertFalse(response.contains("hwjoin1."))
        let audit = try connection.query(
          "SELECT * FROM audit_records WHERE request_id = 'node-add-protected-tty'"
        )
        XCTAssertFalse(audit.isEmpty)
        XCTAssertFalse(audit.joined().compactMap { $0 }.contains { $0.contains("hwjoin1.") })
      }
    }
  }

  func testNodeAddRefusesStandaloneAndOutputRedirectedToAPipe() throws {
    for role in [DaemonRole.standalone, .control] {
      try withPrivateHome { home in
        let keychain = try makeClusterKeychain(in: home)
        defer { SecKeychainDelete(keychain) }
        let fixture = try makeService(home: home, role: role, clusterKeychain: keychain)
        try fixture.service.start()
        defer { fixture.service.stop() }
        let client = try clusterControlClient(socketPath: fixture.socketPath)
        if role == .control {
          XCTAssertEqual(try runClusterInitCLI(client: client, home: home, requestID: "pipe-test-init").exitCode, 0)
        }
        let route = try CLIControlRoute.classify(arguments: [
          "node", "add", "worker-pipe", "--address", "worker.local:8443",
        ]).withWorkingDirectory(home.path)
        XCTAssertTrue(route.mutating)
        let request = ControlRequestEnvelope(
          protocolRevision: .current, requestID: "node-add-pipe", operation: route.operation,
          timeoutMilliseconds: 10_000, idempotencyKey: "node-add-pipe", body: route.requestBody()
        )
        let output = Pipe()
        let response = try client.send(request, inputDescriptor: output.fileHandleForWriting.fileDescriptor)
        let result = try CLIControlResultContract.result(from: response)
        XCTAssertNotEqual(result.exitCode, 0)
        let reason = role == .control
          ? "Private terminal delivery of the worker invitation failed."
          : "an initialized control daemon"
        XCTAssertTrue((result.standardError + result.standardOutput).contains(reason))
        let reader = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(reader, F_GETFL)
        XCTAssertGreaterThanOrEqual(flags, 0)
        guard flags >= 0, fcntl(reader, F_SETFL, flags | O_NONBLOCK) == 0 else {
          throw POSIXError(.EIO)
        }
        var byte: UInt8 = 0
        let count = read(reader, &byte, 1)
        XCTAssertTrue(count == 0 || (count < 0 && errno == EAGAIN))
        let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
        XCTAssertTrue(try store.withValidatedConnection(readOnly: true) { connection in
          try connection.query("SELECT 1 FROM cluster_join_tokens").isEmpty
        })
        XCTAssertTrue(try MacOSKeychainSecretStore(keychain: keychain).listMetadata().isEmpty)
      }
    }
  }

  func testProtectedNodeAddTerminalChild() throws {
    let environment = ProcessInfo.processInfo.environment
    guard let socket = environment["HOSTWRIGHT_NODE_ADD_TEST_SOCKET"],
          let directory = environment["HOSTWRIGHT_NODE_ADD_TEST_DIRECTORY"] else {
      throw XCTSkip("Launched by the native terminal delivery test.")
    }
    let client = try clusterControlClient(socketPath: socket)
    var transport = HostwrightCommandTransportEnvironment.live
    transport.socketPath = { socket }
    transport.workingDirectory = { directory }
    transport.requestID = { "node-add-protected-tty" }
    transport.persistentInputSend = { _, request in
      guard request.operation == "node.add", request.protocolRevision == .current else {
        throw ControlTransportError.invalidDescriptor
      }
      return try client.send(request, inputDescriptor: STDOUT_FILENO)
    }
    let arguments = ["node", "add", "worker-tty", "--address", "worker.local:8443"]
    for _ in 0..<2 {
      let result = HostwrightCommandRunner.run(arguments: arguments, environment: transport)
      XCTAssertEqual(result.exitCode, 0, result.standardError)
      XCTAssertFalse(result.standardOutput.contains("hwjoin1."))
      XCTAssertTrue(result.standardOutput.contains("Invitation for worker-tty"))
    }
    print("Invocation and replay succeeded")
  }

  private func runNodeAddTerminalChild(socket: String, home: URL) throws -> String {
    let executable = try XCTUnwrap(CommandLine.arguments.first)
    let bundle = Bundle(for: HostwrightDaemonControlServiceTests.self).bundleURL.path
    let selector = "HostwrightDaemonTests.HostwrightDaemonControlServiceTests/testProtectedNodeAddTerminalChild"
    let environment = ProcessInfo.processInfo.environment.merging([
      "HOSTWRIGHT_NODE_ADD_TEST_SOCKET": socket,
      "HOSTWRIGHT_NODE_ADD_TEST_DIRECTORY": home.path,
    ]) { _, value in value }
    let path = executable.withCString { strdup($0) }
    defer { free(path) }
    let command = [executable, "-XCTest", selector, bundle]
    var arguments = command.map { argument in argument.withCString { strdup($0) } }
    arguments.append(nil)
    defer { for argument in arguments { free(argument) } }
    var variables = environment.map { entry in "\(entry.key)=\(entry.value)".withCString { strdup($0) } }
    variables.append(nil)
    defer { for variable in variables { free(variable) } }
    guard let path, arguments.dropLast().allSatisfy({ $0 != nil }),
          variables.dropLast().allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }

    var terminal: Int32 = -1
    let pid = arguments.withUnsafeMutableBufferPointer { argv in
      variables.withUnsafeMutableBufferPointer { envp in
        let child = forkpty(&terminal, nil, nil, nil)
        if child == 0 {
          _ = execve(path, argv.baseAddress!, envp.baseAddress!)
          _exit(127)
        }
        return child
      }
    }
    guard pid > 0 else { throw POSIXError(.EIO) }
    defer { _ = close(terminal) }
    var reaped = false
    defer {
      if !reaped {
        _ = kill(pid, SIGKILL)
        _ = waitpid(pid, nil, 0)
      }
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    var bytes = Data()
    var chunk = [UInt8](repeating: 0, count: 4_096)
    var terminalClosed = false
    while .now < deadline {
      if !terminalClosed {
        var descriptor = pollfd(fd: terminal, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 50)
        if ready < 0 {
          if errno == EINTR { continue }
          throw POSIXError(.EIO)
        }
        if ready > 0 {
          let count = chunk.withUnsafeMutableBytes { read(terminal, $0.baseAddress, $0.count) }
          if count < 0, errno != EIO { throw POSIXError(.EIO) }
          if count <= 0 { terminalClosed = true }
          if count > 0 {
            guard bytes.count + count <= 32_768 else { throw POSIXError(.EOVERFLOW) }
            bytes.append(contentsOf: chunk.prefix(count))
          }
        }
      }
      if terminalClosed {
        var status: Int32 = 0
        let waited = waitpid(pid, &status, WNOHANG)
        if waited == pid {
          reaped = true
          guard status == 0 else { throw POSIXError(.ECHILD) }
          return String(decoding: bytes, as: UTF8.self)
        }
        if waited < 0, errno != EINTR { throw POSIXError(.ECHILD) }
        Thread.sleep(forTimeInterval: 0.01)
      }
    }
    throw POSIXError(.ETIMEDOUT)
  }

  func testNodeRemoveAuthorizesExactWorkerAndReplaysDurableRevocation() throws {
    try withPrivateHome { home in
      let keychain = try makeClusterKeychain(in: home)
      defer { SecKeychainDelete(keychain) }
      let fixture = try makeService(home: home, role: .control, clusterKeychain: keychain)
      try fixture.service.start()
      defer { fixture.service.stop() }
      let client = try clusterControlClient(socketPath: fixture.socketPath)
      let initialized = try runClusterInitCLI(client: client, home: home, requestID: "remove-init")
      XCTAssertEqual(initialized.exitCode, 0)
      let control = try XCTUnwrap(try clusterJSON(initialized)["controlNodeUUID"] as? String)
      let worker = UUID().uuidString.lowercased(), neighbor = UUID().uuidString.lowercased()
      let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
      let repository = ClusterWorkerRemovalRepository(store: store)
      let authority = try XCTUnwrap(repository.controlAuthority())
      let port = try reserveLoopbackEnrollmentPort().port
      let stamp = try XCTUnwrap(ClusterNodeRepository.milliseconds(Date()))
      try store.withValidatedConnection { connection in
        try connection.transaction {
          for (uuid, name) in [(worker, "revocation-target"), (neighbor, "revocation-neighbor")] {
            try connection.run("""
              INSERT INTO cluster_nodes (
                node_uuid, name, role, address, condition, versions_json, certificate_generation,
                last_heartbeat_at_ms, leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256
              ) VALUES (?, ?, 'worker', ?, 'Ready', '{}', ?, ?, ?, ?, ?)
              """, bindings: [
                .text(uuid), .text(name), .text("127.0.0.1:\(port)"), .int64(authority.authorityGeneration),
                .int64(stamp), .int64(stamp + 300_000),
                .text(String(repeating: "a", count: 64)), .text(String(repeating: "b", count: 64))
              ])
          }
        }
      }

      let target = ["node", "remove", "revocation-target", "--json"]
      let route = try CLIControlRoute.classify(arguments: target).withWorkingDirectory(home.path)
      XCTAssertEqual(route.operation, "node.remove")
      XCTAssertEqual(route.transport, .persistentControlAPI)
      XCTAssertEqual(route.execution, .unary)
      XCTAssertTrue(route.mutating)
      func request(_ roleRoute: CLIControlRoute, _ id: String, key: String? = nil,
                   revision: ControlProtocolRevision = .current) -> ControlRequestEnvelope {
        ControlRequestEnvelope(
          protocolRevision: revision, requestID: id, operation: roleRoute.operation,
          timeoutMilliseconds: ControlPlaneContract.maximumUnaryDeadlineMilliseconds,
          idempotencyKey: key ?? id, body: roleRoute.requestBody()
        )
      }
      let oldClient = try client.send(request(route, "remove-old", revision: .scheduler))
      XCTAssertEqual(oldClient.reasonCode, .unsupportedProtocolRevision)
      XCTAssertEqual(oldClient.error?.code, "clusterProtocolRevisionRequired")
      let forged = route.withAuthorizationScope(CLIControlAuthorizationScope(projectIdentifier: nil, resourceIdentifier: neighbor))
      XCTAssertThrowsError(try client.send(request(forged, "remove-forged-scope"))) {
        XCTAssertEqual($0 as? ControlTransportError, .peerClosed)
      }

      let subject = "daemon-control-test-owner", timestamp = "2026-08-02T00:00:00Z"
      let workerScope = RBACScope(kind: .resource, identifier: worker)
      let role = try store.rbac.createCustomRole(RBACRoleRecord(
        roleID: "worker-removal-restriction", builtIn: false,
        rules: [RBACRule(identifier: "deny-specific-worker", effect: .deny, resources: [.clusterNode], verbs: [.admin], scope: workerScope)],
        createdBySubjectID: subject, createdAt: timestamp, updatedAt: timestamp
      ), actorSubjectID: subject, timestamp: timestamp)
      let binding = try store.rbac.createBinding(RBACBindingRecord(
        bindingID: "test-worker-removal-restriction", subjectID: subject, roleID: role.roleID,
        scope: workerScope, createdBySubjectID: subject, createdAt: timestamp, updatedAt: timestamp
      ))
      XCTAssertEqual(try client.send(request(route, "remove-denied")).reasonCode, .unauthorized)
      XCTAssertEqual(try repository.controlAuthority(), authority)
      XCTAssertNil(try repository.removal(for: XCTUnwrap(UUID(uuidString: worker))))
      try store.rbac.deleteBinding(id: binding.bindingID, expectedGeneration: binding.generation)

      for controlIdentifier in ["control", control] {
        let refusal = try runClusterCLI(["node", "remove", controlIdentifier, "--json"], client: client, home: home,
                                        requestID: "remove-control-\(controlIdentifier)")
        XCTAssertNotEqual(refusal.exitCode, 0)
        XCTAssertTrue((refusal.standardOutput + refusal.standardError).contains("not an enrolled worker"))
      }
      let first = try runClusterCLI(target, client: client, home: home, requestID: "remove-exact")
      XCTAssertEqual(first.exitCode, 0, first.standardError)
      let result = try clusterJSON(first)
      XCTAssertEqual(result["kind"] as? String, "node.remove")
      XCTAssertEqual(result["nodeUUID"] as? String, worker)
      XCTAssertEqual(result["condition"] as? String, "Revoked")
      XCTAssertEqual(result["membershipEpoch"] as? Int64, authority.membershipEpoch + 1)
      let identity = try HostwrightDaemonControlService.lifecycleOperationIdentity(subjectID: subject, request: request(route, "remove-exact"))
      let operation = HostwrightResourceUUID.legacy(kind: "cluster-worker-removal", identifier: identity)
      XCTAssertEqual(result["clusterOperationUUID"] as? String, operation)

      let replay = try runClusterCLI(target, client: client, home: home, requestID: "remove-exact")
      XCTAssertEqual(replay.exitCode, 0, replay.standardError)
      XCTAssertEqual(replay.standardOutput, first.standardOutput)
      let retryByUUID = try runClusterCLI(["node", "remove", worker, "--json"], client: client, home: home, requestID: "remove-uuid-retry")
      XCTAssertEqual(retryByUUID.exitCode, 0, retryByUUID.standardError)
      XCTAssertEqual(retryByUUID.standardOutput, first.standardOutput)
      let other = try CLIControlRoute.classify(arguments: ["node", "remove", neighbor, "--json"]).withWorkingDirectory(home.path)
      XCTAssertEqual(try client.send(request(other, "remove-collision", key: "remove-exact")).reasonCode, .idempotencyConflict)

      let workerUUID = try XCTUnwrap(UUID(uuidString: worker))
      let intent = try XCTUnwrap(repository.removal(for: workerUUID))
      XCTAssertEqual(intent.id.uuidString.lowercased(), operation)
      XCTAssertEqual(intent.revokedEpoch, authority.membershipEpoch + 1)
      XCTAssertEqual(try repository.controlAuthority()?.membershipEpoch, intent.revokedEpoch)
      XCTAssertNil(try repository.removal(for: XCTUnwrap(UUID(uuidString: neighbor))))
      let shown = try runClusterCLI(["node", "show", worker, "--json"], client: client, home: home, requestID: "remove-show")
      let node = try XCTUnwrap(try clusterJSON(shown)["node"] as? [String: Any])
      XCTAssertEqual(node["condition"] as? String, "Revoked")
      XCTAssertEqual(node["cordoned"] as? Bool, true)
      let events = try store.events.loadAll().filter { $0.type == "cluster.node.removed" }
      XCTAssertEqual(events.count, 1)
      let event = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(events.first).payloadJSONRedacted.utf8)) as? [String: String])
      XCTAssertEqual(event["clusterOperationUUID"], operation)
      XCTAssertEqual(event["nodeUUID"], worker)
    }
  }

  func testNodeRemoveRefusesStandaloneAndWorkerDaemons() throws {
    for role in [DaemonRole.standalone, .worker] {
      try withPrivateHome { home in
        let keychain = try makeClusterKeychain(in: home)
        defer { SecKeychainDelete(keychain) }
        let fixture = try makeService(home: home, role: role, clusterKeychain: keychain,
                                      clusterListenerPolicy: role == .worker ? try reserveLoopbackEnrollmentPort() : nil)
        try fixture.service.start()
        defer { fixture.service.stop() }
        let client = try clusterControlClient(socketPath: fixture.socketPath)
        let result = try runClusterCLI(["node", "remove", UUID().uuidString.lowercased(), "--json"],
                                       client: client, home: home, requestID: "remove-wrong-role")
        XCTAssertNotEqual(result.exitCode, 0)
        XCTAssertTrue((result.standardOutput + result.standardError).contains("authenticated, initialized control daemon"))
        let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
        XCTAssertTrue(try store.withValidatedConnection(readOnly: true) { connection in
          try connection.query("SELECT 1 FROM cluster_control_worker_removals").isEmpty
        })
      }
    }
  }

  func testClusterInitUsesTheAuthenticated23ControlRouteAndRequiresClusterAdmin() throws {
    try withPrivateHome { home in
      let keychain = try makeClusterKeychain(in: home)
      defer { SecKeychainDelete(keychain) }
      let fixture = try makeService(home: home, role: .control, clusterKeychain: keychain)
      let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
      let subject = "daemon-control-test-owner"
      let timestamp = "2026-08-02T00:00:00Z"
      let scope = RBACScope(kind: .global)
      let denyRole = try store.rbac.createCustomRole(RBACRoleRecord(
        roleID: "cluster-admin-restriction", builtIn: false,
        rules: [RBACRule(
          identifier: "deny-cluster-admin", effect: .deny,
          resources: [.cluster], verbs: [.admin], scope: scope
        )], createdBySubjectID: subject, createdAt: timestamp, updatedAt: timestamp
      ), actorSubjectID: subject, timestamp: timestamp)
      let binding = try store.rbac.createBinding(RBACBindingRecord(
        bindingID: "test-cluster-admin-restriction", subjectID: subject,
        roleID: denyRole.roleID, scope: scope, createdBySubjectID: subject,
        createdAt: timestamp, updatedAt: timestamp
      ))
      try fixture.service.start()
      defer { fixture.service.stop() }
      let client = try clusterControlClient(socketPath: fixture.socketPath)
      let route = try CLIControlRoute.classify(arguments: ["cluster", "init", "--json"])
        .withWorkingDirectory(home.path)
      XCTAssertEqual(route.transport, .persistentControlAPI)
      XCTAssertEqual(route.operation, "cluster.init")
      XCTAssertTrue(route.mutating)

      func request(_ id: String, revision: ControlProtocolRevision) -> ControlRequestEnvelope {
        ControlRequestEnvelope(
          protocolRevision: revision, requestID: id, operation: route.operation,
          timeoutMilliseconds: 10_000, idempotencyKey: id, body: route.requestBody()
        )
      }
      let oldClient = try client.send(request("cluster-init-22", revision: .scheduler))
      XCTAssertEqual(oldClient.protocolRevision, .scheduler)
      XCTAssertEqual(oldClient.reasonCode, .unsupportedProtocolRevision)
      XCTAssertEqual(oldClient.error?.code, "clusterProtocolRevisionRequired")
      let denied = try client.send(request("cluster-init-admin-denied", revision: .current))
      XCTAssertEqual(denied.reasonCode, .unauthorized)
      try store.withValidatedConnection(readOnly: true) { connection in
        XCTAssertTrue(try connection.query("SELECT 1 FROM cluster_identity").isEmpty)
      }
      try store.rbac.deleteBinding(id: binding.bindingID, expectedGeneration: binding.generation)

      let first = try runClusterInitCLI(client: client, home: home, requestID: "cluster-init-owner")
      let second = try runClusterInitCLI(client: client, home: home, requestID: "cluster-init-repeat")
      XCTAssertEqual(first.exitCode, 0, first.standardError)
      XCTAssertEqual(second.exitCode, 0, second.standardError)
      let created = try clusterJSON(first)
      let repeated = try clusterJSON(second)
      XCTAssertEqual(created["kind"] as? String, "cluster.init")
      XCTAssertEqual(created["created"] as? Bool, true)
      XCTAssertEqual(repeated["created"] as? Bool, false)
      for key in ["clusterUUID", "controlNodeUUID", "authorityFingerprintSHA256"] {
        XCTAssertNotNil(created[key] as? String)
        XCTAssertEqual(created[key] as? String, repeated[key] as? String)
      }
      XCTAssertEqual(try store.withValidatedConnection(readOnly: true) { connection in
        try connection.query("SELECT role FROM cluster_nodes")
      }, [["control"]])
    }
  }

  func testClusterInitRefusesStandaloneAndAnEnrolledStoreEvenWithControlRole() throws {
    for role in [DaemonRole.standalone, .control] {
      try withPrivateHome { home in
        let keychain = try makeClusterKeychain(in: home)
        defer { SecKeychainDelete(keychain) }
        let fixture = try makeService(home: home, role: role, clusterKeychain: keychain)
        let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
        if role == .control {
          try store.withValidatedConnection { connection in
            let identifiers = (0..<3).map { _ in SQLiteValue.text(UUID().uuidString.lowercased()) }
            try connection.run("""
              INSERT INTO cluster_membership (
                singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
                certificate_generation, membership_epoch
              ) VALUES (1, ?, ?, ?, ?, 1, 1)
              """, bindings: identifiers + [.text(String(repeating: "a", count: 64))])
          }
        }
        try fixture.service.start()
        defer { fixture.service.stop() }
        let client = try clusterControlClient(socketPath: fixture.socketPath)
        let result = try runClusterInitCLI(client: client, home: home, requestID: "cluster-init-refusal")
        XCTAssertNotEqual(result.exitCode, 0)
        let diagnostic = result.standardOutput + result.standardError
        XCTAssertTrue(diagnostic.contains(HostwrightErrorCode.daemonDenied.rawValue), diagnostic)
        let message = role == .standalone ? "--role control" : "A cluster worker cannot initialize a control identity."
        XCTAssertTrue(diagnostic.contains(message), diagnostic)
        XCTAssertEqual(try store.withValidatedConnection(readOnly: true) { connection in
          try connection.query("SELECT 1 FROM cluster_identity")
        }, [])
        let path = try fixture.stateConfiguration.maintenancePaths().accessLockPath + ".cluster-identity"
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
      }
    }
  }

  func testClusterNodeStatusReportsMeasuredCapacityThroughAuthenticatedControlRoute() throws {
    try withPrivateHome { home in
      let keychain = try makeClusterKeychain(in: home)
      defer { SecKeychainDelete(keychain) }
      let fixture = try makeService(home: home, role: .control, clusterKeychain: keychain)
      try fixture.service.start()
      defer { fixture.service.stop() }
      let client = try clusterControlClient(socketPath: fixture.socketPath)
      let list = ["node", "list", "--json"]
      let route = try CLIControlRoute.classify(arguments: list).withWorkingDirectory(home.path)
      XCTAssertEqual(route.transport, .persistentControlAPI)
      XCTAssertEqual(route.operation, "node.list")
      XCTAssertFalse(route.mutating)
      let old = try client.send(ControlRequestEnvelope(
        protocolRevision: .scheduler, requestID: "node-list-old-client", operation: route.operation,
        timeoutMilliseconds: 10_000, body: route.requestBody()
      ))
      XCTAssertEqual(old.reasonCode, .unsupportedProtocolRevision)
      XCTAssertEqual(old.error?.code, "clusterProtocolRevisionRequired")

      let empty = try runClusterCLI(list, client: client, home: home, requestID: "node-list-empty")
      XCTAssertEqual(empty.exitCode, 0, empty.standardError)
      XCTAssertEqual((try clusterJSON(empty)["nodes"] as? [[String: Any]])?.count, 0)
      let created = try runClusterInitCLI(client: client, home: home, requestID: "node-list-init")
      XCTAssertEqual(created.exitCode, 0, created.standardError)
      let nodeID = try XCTUnwrap(try clusterJSON(created)["controlNodeUUID"] as? String)

      let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
      let roster = ClusterNodeRepository(store: store)
      let deadline = ContinuousClock.now + .seconds(12)
      var measured = try roster.load(nameOrUUID: nodeID)
      while measured?.capacityStatus != .current, ContinuousClock.now < deadline {
        Thread.sleep(forTimeInterval: 0.1)
        measured = try roster.load(nameOrUUID: nodeID)
      }
      let report = try XCTUnwrap(measured?.capacity)
      XCTAssertEqual(measured?.condition, "Ready")
      XCTAssertEqual(report.capacity.nodeID.uuidString.lowercased(), nodeID)
      XCTAssertEqual(report.pressure.nodeID, report.capacity.nodeID)
      XCTAssertGreaterThan(report.capacity.capacity["cpu"], 0)
      XCTAssertGreaterThan(report.capacity.capacity["memory"], 0)
      XCTAssertEqual(try roster.load(nameOrUUID: nodeID, now: Date().addingTimeInterval(31))?.capacityStatus, .stale)

      let shown = try runClusterCLI(
        ["node", "show", nodeID, "--json"], client: client, home: home, requestID: "node-show-control"
      )
      XCTAssertEqual(shown.exitCode, 0, shown.standardError)
      let node = try XCTUnwrap(try clusterJSON(shown)["node"] as? [String: Any])
      XCTAssertEqual(node["name"] as? String, "control")
      XCTAssertEqual(node["capacityStatus"] as? String, "current")
      XCTAssertNotNil(node["capacity"])
      XCTAssertNil(node["ca_certificate_der_base64"])

      let subject = "daemon-control-test-owner"
      let timestamp = "2026-08-02T00:00:00Z"
      let scope = RBACScope(kind: .global)
      let restriction = try store.rbac.createCustomRole(RBACRoleRecord(
        roleID: "node-status-restriction", builtIn: false,
        rules: [RBACRule(identifier: "deny-node-read", effect: .deny,
          resources: [.clusterNode], verbs: [.get, .list], scope: scope)],
        createdBySubjectID: subject, createdAt: timestamp, updatedAt: timestamp
      ), actorSubjectID: subject, timestamp: timestamp)
      _ = try store.rbac.createBinding(RBACBindingRecord(
        bindingID: "deny-node-status", subjectID: subject, roleID: restriction.roleID, scope: scope,
        createdBySubjectID: subject, createdAt: timestamp, updatedAt: timestamp
      ))
      let denied = try client.send(ControlRequestEnvelope(
        protocolRevision: .current, requestID: "node-status-no-permission", operation: route.operation,
        timeoutMilliseconds: 10_000, body: route.requestBody()
      ))
      XCTAssertEqual(denied.reasonCode, .unauthorized)
    }
  }

  func testNodeRosterPagesStoredWorkersWithoutInventingCapacity() throws {
    try withPrivateHome { home in
      let keychain = try makeClusterKeychain(in: home)
      defer { SecKeychainDelete(keychain) }
      let fixture = try makeService(home: home, role: .control, clusterKeychain: keychain)
      try fixture.service.start()
      defer { fixture.service.stop() }
      let client = try clusterControlClient(socketPath: fixture.socketPath)
      let result = try runClusterInitCLI(client: client, home: home, requestID: "node-roster-init")
      XCTAssertEqual(result.exitCode, 0, result.standardError)
      fixture.service.stop()
      let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
      let workerIDs = try store.withValidatedConnection { connection in
        try connection.transaction {
          try (0..<ClusterNodeRepository.pageSize).map { index in
            let node = UUID()
            try connection.run("""
              INSERT INTO cluster_nodes (
                node_uuid, name, role, address, condition, versions_json, certificate_generation
              ) VALUES (?, ?, 'worker', '192.0.2.10:4431', 'Unknown', '{}', 1)
              """, bindings: [.text(node.uuidString.lowercased()), .text(String(format: "worker-%03d", index))])
            return node
          }
        }
      }
      let roster = ClusterNodeRepository(store: store)
      let page = try roster.list(after: nil)
      XCTAssertEqual(page.nodes.count, ClusterNodeRepository.pageSize)
      XCTAssertEqual(page.nodes.first?.name, "control")
      let next = try XCTUnwrap(page.nextName)
      let second = try roster.list(after: next)
      XCTAssertEqual(second.nodes.map(\.nodeUUID), Array(workerIDs.suffix(1)))
      XCTAssertNil(second.nextName)
      let worker = try XCTUnwrap(roster.load(nameOrUUID: try XCTUnwrap(workerIDs.last).uuidString))
      XCTAssertEqual(worker.role, .worker)
      XCTAssertEqual(worker.capacityStatus, .unavailable)
      XCTAssertNil(worker.capacity)
      XCTAssertNil(try roster.load(nameOrUUID: "missing-node"))
      XCTAssertThrowsError(try CLICommand.parse(arguments: ["node", "show", "--json"]))
      XCTAssertThrowsError(try CLICommand.parse(arguments: ["node", "list", "--after", "bad/cursor"]))

      try ClusterControlCapacitySampler(store: store).sample()
      try store.withValidatedConnection { connection in
        try connection.run("""
          UPDATE cluster_nodes SET (capacity_sha256, capacity_report_json, capacity_received_at_ms) =
            (SELECT capacity_sha256, capacity_report_json, capacity_received_at_ms FROM cluster_nodes WHERE role = 'control')
          WHERE node_uuid = ?
          """, bindings: [.text(worker.nodeUUID.uuidString.lowercased())])
      }
      XCTAssertThrowsError(try roster.load(nameOrUUID: worker.nodeUUID.uuidString))
    }
  }

  func testClusterNodeHealthMonitorPersistsGraceAndEventsThroughControlCLI() throws {
    try withPrivateHome { home in
      let keychain = try makeClusterKeychain(in: home)
      defer { SecKeychainDelete(keychain) }
      let policy = try ClusterHeartbeatPolicy(notReadySeconds: 5, unknownSeconds: 45)
      let fixture = try makeService(home: home, role: .control, clusterKeychain: keychain, heartbeatPolicy: policy)
      try fixture.service.start()
      defer { fixture.service.stop() }
      let client = try clusterControlClient(socketPath: fixture.socketPath)
      let result = try runClusterInitCLI(client: client, home: home, requestID: "node-health-init")
      XCTAssertEqual(result.exitCode, 0, result.standardError)
      let controlID = try XCTUnwrap(try clusterJSON(result)["controlNodeUUID"] as? String)
      let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
      let now = try XCTUnwrap(ClusterNodeRepository.milliseconds(Date()))
      let worker = UUID()
      try insertHealthWorker(worker, name: "aged-worker", receipt: now - 10_000, expiry: now + 300_000, into: store)

      let deadline = ContinuousClock.now + .seconds(12)
      var conditions = try healthEvents(store: store, nodeID: worker)
      while conditions.isEmpty, ContinuousClock.now < deadline {
        Thread.sleep(forTimeInterval: 0.1)
        conditions = try healthEvents(store: store, nodeID: worker)
      }
      XCTAssertEqual(conditions, ["NotReady"])
      XCTAssertEqual(try healthEvents(store: store, nodeID: try XCTUnwrap(UUID(uuidString: controlID))), ["Ready"])
      XCTAssertEqual(try store.withValidatedConnection(readOnly: true) { connection in
        try connection.query("SELECT heartbeat_not_ready_ms, heartbeat_unknown_ms FROM cluster_identity")
      }, [["5000", "45000"]])

      let shown = try runClusterCLI(
        ["node", "show", "aged-worker", "--json"], client: client, home: home, requestID: "node-health-show"
      )
      XCTAssertEqual(shown.exitCode, 0, shown.standardError)
      let node = try XCTUnwrap(try clusterJSON(shown)["node"] as? [String: Any])
      XCTAssertEqual(node["condition"] as? String, "NotReady")
      XCTAssertEqual(node["capacityStatus"] as? String, "unavailable")
      XCTAssertEqual(try healthEvents(store: store, nodeID: worker), ["NotReady"])

      let events = try runClusterCLI(
        ["events", "--type", "cluster.node.condition-changed", "--output", "json"],
        client: client, home: home, requestID: "node-health-events", revision: .previous
      )
      XCTAssertEqual(events.exitCode, 0, events.standardError)
      let returned = try XCTUnwrap(try clusterJSON(events)["events"] as? [[String: Any]])
      XCTAssertEqual(returned.count, 2)
      XCTAssertTrue(returned.contains { event in
        guard let encoded = event["payloadJSONRedacted"] as? String,
              let fields = try? JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: String]
        else { return false }
        return fields["nodeUUID"] == worker.uuidString.lowercased() && fields["nodeCondition"] == "NotReady"
      })
    }
  }

  func testNodeHealthGraceBoundariesPreserveExactWorkerEventsAndSpecialStates() throws {
    try withPrivateHome { home in
      let keychain = try makeClusterKeychain(in: home)
      defer { SecKeychainDelete(keychain) }
      let fixture = try makeService(home: home, role: .control, clusterKeychain: keychain)
      try fixture.service.start()
      defer { fixture.service.stop() }
      let client = try clusterControlClient(socketPath: fixture.socketPath)
      let result = try runClusterInitCLI(client: client, home: home, requestID: "node-health-boundaries")
      XCTAssertEqual(result.exitCode, 0, result.standardError)
      fixture.service.stop()
      let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
      let initial = Date(timeIntervalSince1970: 1_800_000_000)
      let stamp = try XCTUnwrap(ClusterNodeRepository.milliseconds(initial))
      let live = UUID(), missing = UUID(), future = UUID(), expired = UUID(), skewed = UUID(), revoked = UUID()
      try insertHealthWorker(live, name: "live", receipt: stamp, expiry: stamp + 300_000, condition: "Unknown", into: store)
      try insertHealthWorker(missing, name: "missing", receipt: nil, expiry: stamp + 300_000, into: store)
      try insertHealthWorker(future, name: "future", receipt: stamp + 300_000, expiry: stamp + 400_000, into: store)
      try insertHealthWorker(expired, name: "expired", receipt: stamp, expiry: stamp, into: store)
      try insertHealthWorker(skewed, name: "skewed", receipt: stamp - 300_000, expiry: stamp + 300_000,
                             condition: "VersionSkew", into: store)
      try insertHealthWorker(revoked, name: "revoked", receipt: stamp, expiry: stamp + 300_000,
                             revokedAt: stamp, into: store)
      let roster = ClusterNodeRepository(store: store)
      XCTAssertEqual(try roster.load(nameOrUUID: "live", now: initial)?.condition, "Ready")
      XCTAssertEqual(try roster.load(nameOrUUID: "missing", now: initial)?.condition, "Unknown")
      XCTAssertEqual(try roster.load(nameOrUUID: "future", now: initial)?.condition, "Unknown")
      XCTAssertEqual(try roster.load(nameOrUUID: "expired", now: initial)?.condition, "Unknown")
      XCTAssertEqual(try roster.load(nameOrUUID: "skewed", now: initial)?.condition, "VersionSkew")
      XCTAssertEqual(try roster.load(nameOrUUID: "revoked", now: initial)?.condition, "Revoked")
      XCTAssertEqual(try healthEvents(store: store, nodeID: live), [])

      let health = ClusterHeartbeatRepository(store: store)
      let policy = try ClusterHeartbeatPolicy(notReadySeconds: 5, unknownSeconds: 11)
      try health.refreshConditions(policy: policy, now: initial)
      try health.refreshConditions(now: initial.addingTimeInterval(4))
      XCTAssertEqual(try healthEvents(store: store, nodeID: live), ["Ready"])
      try health.refreshConditions(now: initial.addingTimeInterval(5))
      try health.refreshConditions(now: initial.addingTimeInterval(10))
      XCTAssertEqual(try healthEvents(store: store, nodeID: live), ["Ready", "NotReady"])
      try health.refreshConditions(now: initial.addingTimeInterval(11))

      try store.withValidatedConnection { connection in
        try connection.run("UPDATE cluster_nodes SET last_heartbeat_at_ms = ? WHERE node_uuid = ?",
                           bindings: [.int64(stamp + 12_000), .text(live.uuidString.lowercased())])
      }
      let after = initial.addingTimeInterval(12)
      try ClusterHeartbeatRepository(store: SQLiteStateStore(configuration: fixture.stateConfiguration))
        .refreshConditions(now: after)
      XCTAssertEqual(try roster.load(nameOrUUID: "live", now: after)?.condition, "Ready")
      XCTAssertEqual(try healthEvents(store: store, nodeID: live), ["Ready", "NotReady", "Unknown", "Ready"])
      XCTAssertEqual(try healthEvents(store: store, nodeID: skewed), [])
      XCTAssertEqual(try healthEvents(store: store, nodeID: revoked), [])
    }
  }

  func testNodeHealthDaemonGraceArgumentsRequireAnExactOrderedControlPair() throws {
    let base = ["--foreground", "--role", "control"]
    let options = ["--node-not-ready-after", "10", "--node-unknown-after", "45"]
    let home = "/private/tmp/hostwright-role-test"
    guard case .run(let config) = try DaemonCommand.parse(arguments: base + options, homeDirectory: home, environment: [:])
    else { return XCTFail("Expected daemon run configuration") }
    XCTAssertEqual(config.clusterHeartbeatPolicy, try ClusterHeartbeatPolicy(notReadySeconds: 10, unknownSeconds: 45))
    for arguments in [
      base + ["--node-not-ready-after", "5"],
      base + ["--node-not-ready-after", "4", "--node-unknown-after", "120"],
      base + ["--node-not-ready-after", "30", "--node-unknown-after", "30"],
      base + ["--node-not-ready-after", "30", "--node-unknown-after", "86401"],
      base + options + ["--node-not-ready-after", "11"],
      ["--foreground", "--role", "standalone", "--config", "/private/tmp/example.yml"] + options
    ] {
      XCTAssertThrowsError(try DaemonCommand.parse(arguments: arguments, homeDirectory: home, environment: [:]))
    }
  }

  private func insertHealthWorker(
    _ node: UUID, name: String, receipt: Int64?, expiry: Int64, condition: String = "Ready",
    revokedAt: Int64? = nil, into store: SQLiteStateStore
  ) throws {
    try store.withValidatedConnection { connection in
      let fingerprint = SQLiteValue.text(String(repeating: "a", count: 64))
      try connection.run("""
        INSERT INTO cluster_nodes (
          node_uuid, name, role, address, condition, versions_json, certificate_generation,
          last_heartbeat_at_ms, leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256, revoked_at_ms
        ) VALUES (?, ?, 'worker', '192.0.2.10:4431', ?, '{}', 1, ?, ?, ?, ?, ?)
        """, bindings: [
          .text(node.uuidString.lowercased()), .text(name), .text(condition), receipt.map(SQLiteValue.int64) ?? .null,
          .int64(expiry), fingerprint, fingerprint, revokedAt.map(SQLiteValue.int64) ?? .null
        ])
    }
  }

  private func healthEvents(store: SQLiteStateStore, nodeID: UUID) throws -> [String] {
    try store.events.loadAll().compactMap { event in
      guard event.type == "cluster.node.condition-changed", event.source == "cluster" else { return nil }
      let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(event.payloadJSONRedacted.utf8)) as? [String: String])
      guard payload["nodeUUID"] == nodeID.uuidString.lowercased() else { return nil }
      XCTAssertNotNil(payload["clusterOperationUUID"].flatMap(UUID.init(uuidString:)))
      return try XCTUnwrap(payload["nodeCondition"])
    }
  }

  func testDaemonRoleOptInAndExactClusterInitArguments() throws {
    let control = try DaemonCommand.parse(
      arguments: ["--foreground", "--role", "control"],
      homeDirectory: "/private/tmp/hostwright-role-test", environment: [:]
    )
    guard case .run(let configuration) = control else { return XCTFail("Expected a daemon configuration") }
    XCTAssertEqual(configuration.role, .control)
    XCTAssertEqual(configuration.configPath, "")
    let worker = try DaemonCommand.parse(
      arguments: ["--foreground", "--role", "worker"],
      homeDirectory: "/private/tmp/hostwright-role-test", environment: [:]
    )
    guard case .run(let workerConfiguration) = worker else { return XCTFail("Expected a worker configuration") }
    XCTAssertEqual(workerConfiguration.role, .worker)
    XCTAssertEqual(workerConfiguration.configPath, "")
    XCTAssertThrowsError(try DaemonCommand.parse(arguments: ["--foreground", "--role", "unknown"]))
    XCTAssertThrowsError(try DaemonCommand.parse(arguments: ["--foreground"]))
    XCTAssertThrowsError(try CLIControlRoute.classify(arguments: ["cluster", "init", "--state-db", "/tmp/wrong.sqlite"]))
  }

  func testWorkerEnrollmentRequiresExplicitListenerPolicy() throws {
    let listener = [
      "--cluster-bind-interface", "lo0", "--cluster-bind-address", "127.0.0.1",
      "--cluster-bind-port", "8443", "--cluster-allow-peer", "127.0.0.1/32",
    ]
    let worker = ["--foreground", "--role", "worker"]
    guard case .run(let configuration) = try DaemonCommand.parse(arguments: worker + listener) else {
      return XCTFail("Expected a worker configuration")
    }
    XCTAssertEqual(configuration.clusterListenerPolicy?.port, 8443)
    XCTAssertEqual(configuration.clusterListenerPolicy?.address, "127.0.0.1")
    XCTAssertThrowsError(try DaemonCommand.parse(arguments: worker + Array(listener.dropLast(2))))
    XCTAssertThrowsError(try DaemonCommand.parse(arguments: ["--foreground", "--role", "control"] + listener))
    var wildcard = listener
    wildcard[3] = "0.0.0.0"
    XCTAssertThrowsError(try DaemonCommand.parse(arguments: worker + wildcard))
  }

  func testWorkerListenerPortIsHeldUntilEnrollmentShutsDown() async {
    let handoff = DaemonClusterEnrollment.ListenerHandoff()
    let started = AsyncStream.makeStream(of: Void.self)
    let shutdown = AsyncStream.makeStream(of: Void.self)
    let enrollment = Task {
      await handoff.withPort {
        started.continuation.yield()
        started.continuation.finish()
        for await _ in shutdown.stream {}
        return true
      }
    }
    for await _ in started.stream {}
    let beforeShutdown = await handoff.withPort { true }
    XCTAssertNil(beforeShutdown)
    shutdown.continuation.finish()
    let didEnroll = await enrollment.value
    XCTAssertEqual(didEnroll, true)
    let afterShutdown = await handoff.withPort { true }
    XCTAssertEqual(afterShutdown, true)
  }

  func testProtectedNodeJoinThroughWorkerAndControlDaemons() throws {
    try exerciseWorkerRemoval(.offline)
  }

  func testRemovingConnectedWorkerFencesLiveStreamAndRejectsReconnect() throws {
    try exerciseWorkerRemoval(.liveStream)
  }

  func testRevokedWorkerAcceptsCleanupWithoutAnOrdinaryConnection() throws {
    try exerciseWorkerRemoval(.cleanupOnly)
  }

  #if HOSTWRIGHT_TEST_RUNTIME
  func testReachableRevokedWorkerAutomaticallyStopsOnlyItsOwnedWorkload() throws {
    try exerciseWorkerRemoval(.loadedCleanupOnly)
  }
  #endif

  private enum WorkerRemovalScenario {
    case offline, liveStream, cleanupOnly
    #if HOSTWRIGHT_TEST_RUNTIME
    case loadedCleanupOnly
    #endif
  }

  private func exerciseWorkerRemoval(_ scenario: WorkerRemovalScenario) throws {
    // File Keychains can ignore per-query interaction options.
    var previousInteraction = DarwinBoolean(false)
    try requireKeychainSuccess(SecKeychainGetUserInteractionAllowed(&previousInteraction))
    try requireKeychainSuccess(SecKeychainSetUserInteractionAllowed(false))
    defer {
      XCTAssertEqual(SecKeychainSetUserInteractionAllowed(previousInteraction.boolValue), errSecSuccess)
    }
    try withPrivateHome { controlHome in
      try withPrivateHome { workerHome in
        let controlKeychain = try makeClusterKeychain(in: controlHome)
        defer { XCTAssertEqual(SecKeychainDelete(controlKeychain), errSecSuccess) }
        let workerKeychain = try makeClusterKeychain(in: workerHome)
        defer { XCTAssertEqual(SecKeychainDelete(workerKeychain), errSecSuccess) }
        let controlAuditKeys = InMemoryAuditSigningKeyStore()
        let workerAuditKeys = InMemoryAuditSigningKeyStore()
        let policy = try reserveLoopbackEnrollmentPort()
        let initialControl = try makeService(
          home: controlHome, role: .control, clusterKeychain: controlKeychain, auditSigningKeyStore: controlAuditKeys
        )
        var workerRuntime: any RuntimeAdapter = DaemonControlTestRuntimeAdapter()
        var resetRuntimeMode = ClusterWorkerReset.RuntimeMode.production
        #if HOSTWRIGHT_TEST_RUNTIME
        let recordingRuntime = scenario == .loadedCleanupOnly
          ? HostwrightTestRecordingRuntime(homeDirectory: workerHome, useLifecycleBinding: true) : nil
        if let recordingRuntime {
          workerRuntime = recordingRuntime
          resetRuntimeMode = .isolatedRecording
        }
        #endif
        let worker = try makeService(
          home: workerHome, runtimeAdapter: workerRuntime, role: .worker, clusterKeychain: workerKeychain,
          clusterListenerPolicy: policy, auditSigningKeyStore: workerAuditKeys, runtimeProviderProbes: { [] },
          resetRuntimeMode: resetRuntimeMode
        )
        try worker.service.start()
        defer { stopClusterFixture(worker.service) }
        let workerClient = try clusterControlClient(socketPath: worker.socketPath)
        let controlStore = SQLiteStateStore(configuration: initialControl.stateConfiguration)
        let workerStore = SQLiteStateStore(configuration: worker.stateConfiguration)
        let authority = ClusterEnrollmentAuthority(store: controlStore, keychain: controlKeychain)
        let token: ClusterEnrollmentToken
        do {
          try initialControl.service.start()
          defer { stopClusterFixture(initialControl.service) }
          let client = try clusterControlClient(socketPath: initialControl.socketPath)
          XCTAssertEqual(try runClusterInitCLI(client: client, home: controlHome, requestID: "join-init").exitCode, 0)
          token = try authority.issue(nodeName: "daemon-join-worker", address: "127.0.0.1:\(policy.port)")
        }
        let control = try makeService(
          home: controlHome, role: .control, clusterKeychain: controlKeychain, bootstrapOwner: false,
          auditSigningKeyStore: controlAuditKeys
        )
        try control.service.start()
        defer { stopClusterFixture(control.service) }
        let controlClient = try clusterControlClient(socketPath: control.socketPath)
        let reopened = SQLiteStateStore(configuration: control.stateConfiguration)
        func availableInvitation() throws -> ClusterEnrollmentInvitation {
          try ClusterEnrollmentRepository(store: reopened).available(
            tokenID: token.invitation.tokenID,
            nowMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000)
          ).invitation
        }
        XCTAssertEqual(try availableInvitation(), token.invitation)
        let exported = try token.exportForOperator()
        let route = try CLIControlRoute.classify(arguments: ["node", "join", "--json"]).withWorkingDirectory(workerHome.path)
        func join(requestID: String, timeoutMilliseconds: Int) throws -> CLIRunResult {
          let input = Pipe()
          try input.fileHandleForWriting.write(contentsOf: Data(exported.utf8))
          try input.fileHandleForWriting.close()
          let request = ControlRequestEnvelope(
            protocolRevision: .current, requestID: requestID, operation: route.operation,
            timeoutMilliseconds: timeoutMilliseconds, idempotencyKey: requestID, body: route.requestBody()
          )
          let response = try workerClient.send(request, inputDescriptor: input.fileHandleForReading.fileDescriptor)
          return try CLIControlResultContract.result(from: response)
        }
        let result = try join(requestID: "join-worker-daemon", timeoutMilliseconds: 25_000)
        XCTAssertFalse((result.standardOutput + result.standardError).contains(exported))
        XCTAssertEqual(result.exitCode, 0)
        let node = token.invitation.workerNodeUUID.uuidString.lowercased()
        let output = try clusterJSON(result)
        XCTAssertEqual(output["kind"] as? String, "node.join")
        XCTAssertEqual(output["nodeUUID"] as? String, node)
        let credential = try ClusterWorkerMembershipRepository(store: workerStore).workerCredential()
        XCTAssertEqual(output["membershipEpoch"] as? Int64, credential.membershipEpoch)
        XCTAssertThrowsError(try availableInvitation()) {
          XCTAssertEqual($0 as? ClusterEnrollmentStateError, .unavailableInvitation)
        }
        let retry = try join(requestID: "join-worker-daemon-retry", timeoutMilliseconds: 2_000)
        XCTAssertEqual(retry.exitCode, 0)
        XCTAssertEqual((try clusterJSON(retry))["membershipEpoch"] as? Int64, credential.membershipEpoch)
        let retained = try ClusterWorkerMembershipRepository(store: workerStore).workerCredential()
        XCTAssertEqual(retained.serverSHA256, credential.serverSHA256)
        func readRosterNode() throws -> [String: Any] {
          let show = try runClusterCLI(
            ["node", "show", node, "--json"], client: controlClient, home: controlHome,
            requestID: "join-show-worker-\(UUID().uuidString)"
          )
          XCTAssertEqual(show.exitCode, 0)
          return try XCTUnwrap(try clusterJSON(show)["node"] as? [String: Any])
        }
        func waitForHeartbeat(after receipt: Int64 = 0) throws -> [String: Any] {
          let deadline = ContinuousClock.now + .seconds(14)
          var record = try readRosterNode()
          while (record["lastHeartbeatAtMilliseconds"] as? Int64 ?? 0) <= receipt,
                ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            record = try readRosterNode()
          }
          return record
        }
        let rosterNode = try waitForHeartbeat()
        XCTAssertEqual((rosterNode["nodeUUID"] as? String)?.lowercased(), node)
        XCTAssertEqual(rosterNode["condition"] as? String, "Ready")
        XCTAssertEqual(rosterNode["capacityStatus"] as? String, "current")
        XCTAssertNotNil(rosterNode["lastHeartbeatAtMilliseconds"] as? Int64)

        let priorReceipt = try controlStore.withValidatedConnection { connection in
          try connection.transaction {
            let observed = try connection.query(
              "SELECT last_heartbeat_at_ms FROM cluster_nodes WHERE node_uuid = ?", bindings: [.text(node)]
            )
            try connection.run("UPDATE cluster_identity SET membership_epoch = membership_epoch + 1 WHERE singleton = 1")
            return try XCTUnwrap((observed.first?.first ?? nil).flatMap(Int64.init))
          }
        }
        let refreshed = try waitForHeartbeat(after: priorReceipt)
        XCTAssertGreaterThan(refreshed["lastHeartbeatAtMilliseconds"] as? Int64 ?? 0, priorReceipt)
        XCTAssertEqual(try ClusterWorkerMembershipRepository(store: workerStore).workerCredential(), credential)
        #if HOSTWRIGHT_TEST_RUNTIME
        let loaded = try recordingRuntime.map {
          try LoadedRemovalWorkload(runtime: $0, store: workerStore, credential: credential, keychain: workerKeychain)
        }
        #endif

        if scenario != .offline {
          let service = try XCTUnwrap(control.service as? HostwrightDaemonControlService)
          let removals = ClusterWorkerRemovalRepository(store: controlStore)
          let workerUUID = token.invitation.workerNodeUUID
          let link = try XCTUnwrap(service.clusterControlLinks.link(for: workerUUID))
          let removal: ClusterWorkerRemovalIntent
          if scenario == .liveStream {
            let openStream = try hostwrightWaitForAsync {
              let stream = try await link.session.openStream()
              try await stream.sendFrame(ClusterEnrolledHeartbeat.capacityHeader(link.session.clusterOperationUUID),
                                             maximumPayloadBytes: ClusterEnrolledHeartbeat.capacityHeaderBytes)
              return stream
            }
            defer { openStream.cancel() }
            let activeRead = Task {
              try await withQUICTimeout(.seconds(4)) {
                try await openStream.receiveFrame(maximumPayloadBytes: 1)
              }
            }
            defer { activeRead.cancel() }
            let removed = try runClusterCLI(
              ["node", "remove", node, "--json"], client: controlClient, home: controlHome,
              requestID: "remove-with-live-stream"
            )
            XCTAssertEqual(removed.exitCode, 0, removed.standardError)
            XCTAssertEqual((try clusterJSON(removed))["condition"] as? String, "Revoked")
            removal = try XCTUnwrap(removals.removal(for: workerUUID))
            do {
              let frame = try hostwrightWaitForAsync { try await activeRead.value }
              XCTAssertNil(frame, "The previously opened stream returned a frame after the worker was revoked")
            } catch ClusterQUICLinkError.timedOut {
              XCTFail("Revocation left the previously opened stream alive")
            } catch ClusterQUICLinkError.closed {
              // Cancellation of the native connection is also a terminal result.
            }
          } else {
            let current = try XCTUnwrap(removals.controlAuthority())
            let (intent, retired) = try service.clusterControlLinks.revoke(
              workerUUID, authority: current, operation: UUID(), repository: removals
            )
            retired?.session.cancel()
            removal = intent
          }
          XCTAssertNil(service.clusterControlLinks.link(for: workerUUID))
          XCTAssertThrowsError(try hostwrightWaitForAsync { try await link.session.openStream() }) {
            XCTAssertEqual($0 as? ClusterEnrolledLinkError, .unauthorizedPeer)
          }
          let revokedAuthority = try XCTUnwrap(removals.controlAuthority())
          XCTAssertEqual(revokedAuthority.membershipEpoch, removal.revokedEpoch)
          XCTAssertThrowsError(try hostwrightWaitForAsync {
            try await DaemonClusterHeartbeats.connect(
              link.target, authority: revokedAuthority, enrollment: authority, authorityRepository: removals
            )
          }) {
            XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied)
          }
          if scenario != .liveStream {
            // The control daemon also recovers pending removals. Share its delivery guard
            // so two cleanup-only connections cannot race to reset the same worker.
            let delivery = DaemonClusterRemovalDelivery(
              store: controlStore, links: service.clusterControlLinks, enrollment: authority, auditRecorder: nil
            )
            try hostwrightWaitForAsync { try await delivery.deliver(removal) }
          }
          let resets = ClusterWorkerResetRepository(store: workerStore)
          let deadline = ContinuousClock.now + .seconds(10)
          while ContinuousClock.now < deadline {
            if try resets.status()?.completed == true,
               try scenario == .liveStream || removals.deliveryRecorded(removal) { break }
            Thread.sleep(forTimeInterval: 0.1)
          }
          if scenario != .liveStream { XCTAssertTrue(try removals.deliveryRecorded(removal)) }
          let reset = try XCTUnwrap(try resets.status())
          XCTAssertEqual(reset.id, removal.id)
          XCTAssertTrue(reset.completed)
          XCTAssertThrowsError(try ClusterWorkerMembershipRepository(store: workerStore).workerCredential())
          XCTAssertEqual(try readRosterNode()["condition"] as? String, "Revoked")
          #if HOSTWRIGHT_TEST_RUNTIME
          if scenario == .loadedCleanupOnly {
            try XCTUnwrap(loaded).verifyCompletion(reset, removal: removal, store: workerStore, keychain: workerKeychain)
          }
          #endif
          return
        }

        stopClusterFixture(control.service)
        let preview = try runClusterCLI(
          ["node", "reset", "--dry-run", "--json"], client: workerClient, home: workerHome,
          requestID: "worker-offline-reset-preview"
        )
        XCTAssertEqual(preview.exitCode, 0)
        let previewRecord = try clusterJSON(preview)
        let plan = try XCTUnwrap(previewRecord["planSHA256"] as? String)
        XCTAssertEqual(previewRecord["disposition"] as? String, "preview")
        let wrong = try runClusterCLI(
          ["node", "reset", "--confirm-plan", String(repeating: "0", count: 64), "--json"],
          client: workerClient, home: workerHome, requestID: "worker-offline-reset-wrong-plan"
        )
        XCTAssertNotEqual(wrong.exitCode, 0)
        XCTAssertEqual(try ClusterWorkerMembershipRepository(store: workerStore).workerCredential(), credential)
        let arguments = ["node", "reset", "--confirm-plan", plan, "--json"]
        for requestID in ["worker-offline-reset", "worker-offline-reset-replay"] {
          let result = try runClusterCLI(arguments, client: workerClient, home: workerHome, requestID: requestID)
          XCTAssertEqual(result.exitCode, 0)
          XCTAssertEqual(try clusterJSON(result)["disposition"] as? String, "completed")
        }
        XCTAssertThrowsError(try ClusterWorkerMembershipRepository(store: workerStore).workerCredential())
        XCTAssertEqual(try ClusterWorkerResetRepository(store: workerStore).status()?.completed, true)
      }
    }
  }

  private func stopClusterFixture(_ service: any DaemonControlServing) {
    guard let controlService = service as? HostwrightDaemonControlService else {
      service.stop()
      XCTFail("Expected the daemon control service.")
      return
    }
    XCTAssertNoThrow(try hostwrightWaitForAsync { await controlService.stopAndDrainClusterLink() })
  }

  func testWorkerAPIRejectsClusterOwnedMutationWithStableControlNodeError() throws {
    try withPrivateHome { home in
      let fixture = try makeService(home: home, role: .worker)
      let store = SQLiteStateStore(configuration: fixture.stateConfiguration)
      let cluster = UUID().uuidString.lowercased()
      let control = UUID().uuidString.lowercased()
      let project = HostwrightResourceUUID.legacy(kind: "project", identifier: "project-cluster-owned")
      let digest = String(repeating: "a", count: 64)
      try store.withValidatedConnection { connection in
        try connection.transaction {
          try connection.run("""
            INSERT INTO cluster_membership (
              singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256,
              certificate_generation, membership_epoch
            ) VALUES (1, ?, ?, ?, ?, 1, 1)
            """, bindings: [.text(cluster), .text(UUID().uuidString.lowercased()),
                            .text(control), .text(digest)])
          try connection.run("""
            INSERT INTO cluster_accepted_assignments (
              assignment_uuid, project_uuid, cluster_uuid, generation, fencing_token,
              manifest_sha256, placement_map_sha256, node_plan_sha256
            ) VALUES (?, ?, ?, 1, ?, ?, ?, ?)
            """, bindings: [.text(UUID().uuidString.lowercased()), .text(project), .text(cluster),
                            .text(UUID().uuidString.lowercased()),
                            .text(digest), .text(digest), .text(digest)])
        }
      }
      let manifest = home.appendingPathComponent("owned.yaml")
      try Data("""
        version: 3
        project: cluster-owned
        services:
          api:
            image: example.invalid/api:latest
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
        """.utf8).write(to: manifest)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifest.path)
      let route = try CLIControlRoute.classify(arguments: ["up", manifest.path, "--confirm-plan", digest])
        .withAuthorizationScope(CLIControlAuthorizationScope(projectIdentifier: project, resourceIdentifier: nil))
      try fixture.service.start()
      defer { fixture.service.stop() }
      let client = try clusterControlClient(socketPath: fixture.socketPath)
      let response = try client.send(ControlRequestEnvelope(
        requestID: "worker-owned-test", operation: route.operation,
        timeoutMilliseconds: 30_000, idempotencyKey: "worker-owned-test", body: route.requestBody()
      ))
      XCTAssertEqual(response.error?.code, "workerClusterOwned")
      XCTAssertTrue(response.error?.message.contains(control) == true)
      XCTAssertNil(try ClusterWorkerMutationGuard(store: store).protection(projectUUID: UUID()))
    }
  }

  private func clusterControlClient(socketPath: String) throws -> PersistentControlClient {
    let identity = try DarwinCurrentControlCodeIdentity.inspect()
    return PersistentControlClient(
      socketPath: socketPath,
      serverTrustPolicy: PersistentControlServerTrustPolicy(
        pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
      )
    )
  }

  private func runClusterInitCLI(
    client: PersistentControlClient, home: URL, requestID: String
  ) throws -> CLIRunResult {
    try runClusterCLI(["cluster", "init", "--json"], client: client, home: home, requestID: requestID)
  }

  private func runClusterCLI(
    _ arguments: [String], client: PersistentControlClient, home: URL, requestID: String,
    revision: ControlProtocolRevision = .current
  ) throws -> CLIRunResult {
    var transport = HostwrightCommandTransportEnvironment.live
    transport.socketPath = { client.socketPath }
    transport.workingDirectory = { home.path }
    transport.requestID = { requestID }
    transport.persistentSend = { _, request in
      XCTAssertEqual(request.protocolRevision, revision)
      return try client.send(request)
    }
    return HostwrightCommandRunner.run(arguments: arguments, environment: transport)
  }

  private func clusterJSON(_ result: CLIRunResult) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
  }

  private func makeClusterKeychain(in home: URL) throws -> SecKeychain {
    let password = Data(UUID().uuidString.utf8)
    var created: SecKeychain?
    let status = home.appendingPathComponent("cluster.keychain-db").path.withCString { path in
      password.withUnsafeBytes { bytes in
        SecKeychainCreate(path, UInt32(bytes.count), bytes.baseAddress, false, nil, &created)
      }
    }
    try requireKeychainSuccess(status)
    let keychain = try XCTUnwrap(created)
    let unlock = password.withUnsafeBytes { bytes in
      SecKeychainUnlock(keychain, UInt32(bytes.count), bytes.baseAddress, true)
    }
    if unlock != errSecSuccess {
      XCTAssertEqual(SecKeychainDelete(keychain), errSecSuccess)
      try requireKeychainSuccess(unlock)
    }
    return keychain
  }

  private func requireKeychainSuccess(_ status: OSStatus) throws {
    guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
  }

  func testOwnerAuditExportTraversesAuthenticatedPagesWhileTrailAdvances() throws {
    try withPrivateHome { home in
      let keys = InMemoryAuditSigningKeyStore()
      let fixture = try makeService(home: home, auditSigningKeyStore: keys)
      let trail = TamperEvidentAuditTrail(store: SQLiteStateStore(configuration: fixture.stateConfiguration), keyStore: keys)
      for index in 0..<350 {
        _ = try trail.append(.init(subjectID: "daemon-control-test-owner", requestID: "seed-\(index)",
          target: "cluster", action: .operation, outcome: "accepted", reasonCode: "accepted",
          payloadDigest: "sha256:" + String(repeating: "a", count: 64)))
      }
      try fixture.service.start()
      defer { fixture.service.stop() }
      let identity = try DarwinCurrentControlCodeIdentity.inspect()
      let socket = fixture.socketPath
      let trust = PersistentControlServerTrustPolicy(pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash])
      var environment = HostwrightCommandTransportEnvironment.live
      environment.socketPath = { socket }
      environment.persistentSend = { path, request in
        let reply = try PersistentControlClient(socketPath: path, serverTrustPolicy: trust).send(request)
        XCTAssertEqual(reply.status, .completed, "Unexpected audit export result: \(reply.reasonCode)")
        return reply
      }
      let result = HostwrightCommandRunner.run(arguments: ["audit", "export", "--socket", socket], environment: environment)
      XCTAssertEqual(result.exitCode, 0, result.standardError)
      let bytes = Data(result.standardOutput.utf8)
      XCTAssertGreaterThan(bytes.count, AuditExportLimits.chunkBytes)
      let report = try TamperEvidentAuditTrail.verifyExport(bytes)
      XCTAssertGreaterThanOrEqual(report.recordCount, 350)
      XCTAssertGreaterThan(trail.verify().recordCount, report.recordCount)
    }
  }

  func testPersistentPluginReadTraversesAuthenticationRBACAndAuditPipeline() throws {
    try withPrivateHome { home in
      let fixture = try makeService(home: home)
      try fixture.service.start()
      defer { fixture.service.stop() }
      let identity = try DarwinCurrentControlCodeIdentity.inspect()
      let client = PersistentControlClient(
        socketPath: fixture.socketPath,
        serverTrustPolicy: PersistentControlServerTrustPolicy(
          pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]))
      let request = ControlRequestEnvelope(
        requestID: "plugin-persistent-list", operation: "plugin.list",
        timeoutMilliseconds: 10_000, body: .object([:]))
      let response = try client.send(request)
      XCTAssertEqual(response.status, .completed)
      XCTAssertEqual(response.reasonCode, .completed)
      XCTAssertEqual(response.result, .array([]))

      let replay = try client.send(request)
      XCTAssertEqual(replay, response)
      let store = SQLiteStateStore(path: fixture.statePath)
      let auditCount = try store.withConnection(createIfNeeded: false, readOnly: true) {
        try $0.query(
          "SELECT COUNT(*) FROM audit_records WHERE request_id = ?",
          bindings: [.text(request.requestID)]).first?.first.flatMap { $0.flatMap(Int.init) } ?? 0
      }
      XCTAssertGreaterThanOrEqual(auditCount, 1)
      XCTAssertNil(try ControlRequestRepository(store: store).load(request.requestID))
    }
  }

  func testPersistentPluginUninstallPersistsTerminalStateAndReplaysIdempotently() throws {
    try withPrivateHome { home in
      let fixture = try makeService(home: home)
      let resolution = try HostwrightLocalPathResolver.resolve(
        homeDirectory: home.path,
        environment: [:]
      )
      let store = SQLiteStateStore(path: fixture.statePath)
      let seeded = try seedStagedPluginPackage(
        home: home,
        applicationSupportDirectory: resolution.layout.applicationSupportDirectory,
        repository: store.plugins
      )

      try fixture.service.start()
      defer { fixture.service.stop() }

      let identity = try DarwinCurrentControlCodeIdentity.inspect()
      let client = PersistentControlClient(
        socketPath: fixture.socketPath,
        serverTrustPolicy: PersistentControlServerTrustPolicy(
          pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
        )
      )
      let session = try client.connectSession()
      defer { session.close() }
      let request = ControlRequestEnvelope(
        requestID: "plugin-persistent-uninstall",
        operation: "plugin.uninstall",
        timeoutMilliseconds: 10_000,
        idempotencyKey: "plugin-persistent-uninstall-key",
        body: .object([
          "packageDigest": .string(seeded.packageDigest),
          "expectedGeneration": .integer(Int64(seeded.generation)),
        ])
      )

      let first = try session.send(request)
      XCTAssertEqual(first.status, .completed)
      XCTAssertEqual(first.reasonCode, .completed)
      XCTAssertNotNil(first.operationRef)

      let replay = try session.send(request)
      XCTAssertEqual(replay, first)

      let terminal = try XCTUnwrap(store.plugins.package(digest: seeded.packageDigest))
      XCTAssertEqual(terminal.lifecycleState, .uninstalled)
      XCTAssertEqual(terminal.generation, seeded.generation + 1)
      XCTAssertEqual(terminal.ownershipLedger, seeded.ownershipLedger)
      XCTAssertFalse(FileManager.default.fileExists(atPath: terminal.storagePath))
      XCTAssertNil(try store.plugins.activation(identifier: terminal.manifest.identifier))
      XCTAssertEqual(
        try store.plugins.rollback(operationID: request.requestID)?.status,
        "succeeded"
      )
      XCTAssertEqual(
        try store.plugins.rollback(operationID: request.requestID)?.stage,
        "complete"
      )

      let requests = ControlRequestRepository(store: store)
      let persisted = try XCTUnwrap(try requests.load(request.requestID))
      XCTAssertEqual(persisted.status, .completed)
      XCTAssertEqual(persisted.operationReference, first.operationRef)
      XCTAssertEqual(
        try requests.load(
          subjectID: "daemon-control-test-owner",
          idempotencyKey: "plugin-persistent-uninstall-key"
        ),
        persisted
      )

      let auditEvents = try store.withConnection(createIfNeeded: false, readOnly: true) {
        try $0.query(
          "SELECT action, outcome, reason_code FROM audit_records WHERE request_id = ? ORDER BY sequence",
          bindings: [.text(request.requestID)]
        )
      }
      XCTAssertTrue(auditEvents.contains(["authorization", "allow", "authorization.allowed"]))
      XCTAssertTrue(auditEvents.contains(["admission", "allowed", "admission.allowed"]))
      XCTAssertTrue(auditEvents.contains(["request", "accepted", "accepted"]))
      XCTAssertTrue(auditEvents.contains(["operation", "completed", "completed"]))
    }
  }

  func testInterruptedUnaryRecoveryRetriesAuditBeforeTerminalState() throws {
    try withPrivateHome { home in
      let store = SQLiteStateStore(path: home.appendingPathComponent("state.sqlite").path)
      try store.migrate()
      try store.controlIdentities.bootstrap(ControlPeerIdentityRecord(
        subjectID: "recovery-owner",
        userID: UInt32(geteuid()),
        codeIdentity: CodeIdentity(
          signingIdentifier: "recovery-owner",
          codeDirectoryHash: String(repeating: "a", count: 40),
          validationMode: .pinnedAdHoc
        ),
        declaredBySubjectID: "recovery-owner",
        declaredAt: "2026-08-02T00:00:00Z",
        updatedAt: "2026-08-02T00:00:00Z"
      ))
      let repository = ControlRequestRepository(store: store)
      _ = try repository.record(ControlRequestSubmission(
        request: ControlRequestRecord(
          requestID: "restart-recovery-request",
          subjectID: "recovery-owner",
          idempotencyKey: "restart-recovery-key",
          requestDigestSHA256: String(repeating: "b", count: 64),
          status: .accepted,
          operationReference: "unary:" + String(repeating: "c", count: 64),
          createdAt: "2026-08-02T00:00:00Z",
          updatedAt: "2026-08-02T00:00:00Z"
        ),
        idempotencyExpiresAt: "2026-08-03T00:00:00Z"
      ))
      let recorder = FailOnceAuditRecorder()
      let now = { Date(timeIntervalSince1970: 1_785_715_200) }

      XCTAssertThrowsError(try HostwrightDaemonControlService.recoverInterruptedUnaryRequests(
        repository: repository,
        auditRecorder: recorder,
        now: now
      ))
      XCTAssertEqual(try repository.load("restart-recovery-request")?.status, .accepted)

      XCTAssertEqual(try HostwrightDaemonControlService.recoverInterruptedUnaryRequests(
        repository: repository,
        auditRecorder: recorder,
        now: now
      ), 1)
      XCTAssertEqual(try repository.load("restart-recovery-request")?.status, .error)
      XCTAssertEqual(recorder.recordedEvents.count, 1)
      XCTAssertEqual(recorder.recordedEvents.first?.reasonCode, "operation.interrupted-by-daemon-restart")
    }
  }

  func testStopPreservesSocketThatReplacedTheOwnedInode() throws {
    try withPrivateHome { home in
      let fixture = try makeService(home: home)
      let service = fixture.service
      try service.start()
      defer { service.stop() }

      var owned = stat()
      XCTAssertEqual(lstat(fixture.socketPath, &owned), 0)
      XCTAssertEqual(unlink(fixture.socketPath), 0)
      let replacement = try bindSocket(at: fixture.socketPath)
      defer {
        _ = Darwin.close(replacement)
        _ = unlink(fixture.socketPath)
      }

      service.stop()

      var retained = stat()
      XCTAssertEqual(lstat(fixture.socketPath, &retained), 0)
      XCTAssertEqual(retained.st_mode & S_IFMT, S_IFSOCK)
      XCTAssertNotEqual(UInt64(retained.st_ino), UInt64(owned.st_ino))
    }
  }

  private func makeService(
    home: URL,
    explicitStateName: String? = nil,
    runtimeAdapter: any RuntimeAdapter = DaemonControlTestRuntimeAdapter(),
    role: DaemonRole = .standalone,
    clusterKeychain: SecKeychain? = nil,
    heartbeatPolicy: ClusterHeartbeatPolicy? = nil,
    clusterListenerPolicy: ClusterNodeListenerPolicy? = nil,
    bootstrapOwner: Bool = true,
    auditSigningKeyStore: (any AuditSigningKeyStoring)? = nil,
    runtimeProviderProbes: (@Sendable () async -> [RuntimeProviderProbeResult])? = nil,
    resetRuntimeMode: ClusterWorkerReset.RuntimeMode = .production
  ) throws -> (
    service: any DaemonControlServing,
    socketPath: String,
    statePath: String,
    accessLockPath: String,
    stateConfiguration: StateStoreConfiguration
  ) {
    let defaultResolution = try HostwrightLocalPathResolver.resolve(
      homeDirectory: home.path,
      environment: [:]
    )
    let resolution: HostwrightLocalPathResolution
    if let explicitStateName {
      resolution = try HostwrightLocalPathResolver.resolve(
        explicitStateDatabasePath: URL(
          fileURLWithPath: defaultResolution.layout.stateDirectory,
          isDirectory: true
        ).appendingPathComponent(explicitStateName).path,
        homeDirectory: home.path,
        environment: [:]
      )
    } else {
      resolution = defaultResolution
    }
    if explicitStateName != nil {
      try FileManager.default.createDirectory(
        at: URL(fileURLWithPath: resolution.layout.stateDirectory, isDirectory: true),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      XCTAssertEqual(chmod(resolution.layout.applicationSupportDirectory, 0o700), 0)
      XCTAssertEqual(chmod(resolution.layout.stateDirectory, 0o700), 0)
    }
    let stateConfiguration = StateStoreConfiguration(localPathResolution: resolution)
    try stateConfiguration.prepareRuntimeSupport()
    let store = SQLiteStateStore(configuration: stateConfiguration)
    try store.migrate()
    if bootstrapOwner {
      let identity = try DarwinCurrentControlCodeIdentity.inspect()
      try store.controlIdentities.bootstrap(
        ControlPeerIdentityRecord(
          subjectID: "daemon-control-test-owner",
          userID: UInt32(geteuid()),
          codeIdentity: identity,
          declaredBySubjectID: "daemon-control-test-owner",
          declaredAt: "2026-08-02T00:00:00Z",
          updatedAt: "2026-08-02T00:00:00Z"
        )
      )
      try store.rbac.bootstrapDefaultRolesAndOwner(
        subjectID: "daemon-control-test-owner",
        timestamp: "2026-08-02T00:00:00Z"
      )
    }
    let configPath = home.appendingPathComponent("hostwright.yaml")
    try Data("version: 3\nproject: daemon-control-tests\nservices: {}\n".utf8).write(to: configPath)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath.path)
    let configuration = DaemonConfiguration(
      role: role,
      configPath: role == .control ? "" : configPath.path,
      stateStoreConfiguration: stateConfiguration,
      lockFilePath: resolution.layout.daemonLock,
      maxIterations: 1,
      clusterHeartbeatPolicy: heartbeatPolicy,
      clusterListenerPolicy: clusterListenerPolicy
    )
    var commandEnvironment = CLIEnvironment.live
    commandEnvironment.runtimeAdapter = { runtimeAdapter }
    commandEnvironment.runtimeAdapterForProvider = { _ in runtimeAdapter }
    if let runtimeProviderProbes { commandEnvironment.runtimeProviderProbes = runtimeProviderProbes }
    commandEnvironment.clusterWorkerResetRuntimeMode = resetRuntimeMode
    return (
      try HostwrightDaemonControlService.make(
        configuration: configuration,
        commandEnvironment: commandEnvironment,
        clusterKeychain: clusterKeychain,
        auditSigningKeyStore: auditSigningKeyStore
      ),
      resolution.layout.controlSocket,
      resolution.stateDatabasePath,
      try stateConfiguration.maintenancePaths().accessLockPath,
      stateConfiguration
    )
  }

  private func reserveLoopbackEnrollmentPort() throws -> ClusterNodeListenerPolicy {
    let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard socket >= 0 else { throw POSIXError(.EIO) }
    defer { close(socket) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    try withUnsafeMutablePointer(to: &address) { pointer in
      try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { endpoint in
        guard Darwin.bind(socket, endpoint, size) == 0,
          Darwin.getsockname(socket, endpoint, &size) == 0 else { throw POSIXError(.EIO) }
      }
    }
    return try ClusterNodeListenerPolicy(
      interface: "lo0", address: "127.0.0.1", port: UInt16(bigEndian: address.sin_port),
      allowedPeerCIDRs: ["127.0.0.1/32"]
    )
  }

  private func bindSocket(at path: String) throws -> Int32 {
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else {
      throw POSIXError(.ENFILE)
    }
    var address = sockaddr_un()
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
      _ = Darwin.close(descriptor)
      throw POSIXError(.ENAMETOOLONG)
    }
    address.sun_len = UInt8(MemoryLayout<sa_family_t>.size + bytes.count + 1)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
      destination.initializeMemory(as: UInt8.self, repeating: 0)
      destination.copyBytes(from: bytes)
    }
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(
          descriptor,
          $0,
          socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + 1)
        )
      }
    }
    guard result == 0, chmod(path, 0o600) == 0 else {
      _ = Darwin.close(descriptor)
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return descriptor
  }

  private func seedStagedPluginPackage(
    home: URL,
    applicationSupportDirectory: String,
    repository: PluginLifecycleRepository
  ) throws -> PluginPackageRecord {
    let content = Data("persistent plugin fixture".utf8)
    let contentDigests = [PluginContentDigest(path: "plugin.wasm", digest: pluginDigest(content))]
    let packageDigest = pluginDigest(try ControlPlaneCanonicalJSON.encode(
      PluginContentIndexFixture(schemaVersion: 1, contentDigests: contentDigests)
    ))
    let manifest = PluginPackageManifest(
      identifier: "dev.hostwright.persistent-plugin",
      packageVersion: "1.0.0",
      hostwrightCompatibility: ">=0.0.2,<0.0.3",
      providerKind: .wasi,
      entrypoint: "plugin.wasm",
      grants: [PluginGrant(capability: .diagnostics, scope: "read")],
      artifactDigest: contentDigests[0].digest,
      contentDigests: contentDigests,
      provenance: PluginProvenance(
        checksum: packageDigest,
        signature: "persistent-fixture-signature",
        signerIdentifier: "dev.hostwright.persistent-plugin-signer",
        source: PluginSource(kind: .localDirectory, locator: home.appendingPathComponent("source").path)
      ),
      cmsSignature: "persistent-fixture-signature",
      signerIdentifier: "dev.hostwright.persistent-plugin-signer"
    )
    let manifestData = try ControlPlaneCanonicalJSON.encode(manifest)
    let pluginRootURL = URL(
      fileURLWithPath: applicationSupportDirectory,
      isDirectory: true
    )
      .appendingPathComponent("plugins-v1", isDirectory: true)
    if mkdir(pluginRootURL.path, 0o700) != 0, errno != EEXIST {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let packagesURL = pluginRootURL.appendingPathComponent("packages", isDirectory: true)
    if mkdir(packagesURL.path, 0o700) != 0, errno != EEXIST {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let packageURL = packagesURL
      .appendingPathComponent(String(packageDigest.dropFirst("sha256:".count)), isDirectory: true)
    try FileManager.default.createDirectory(
      at: packageURL,
      withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700]
    )
    let manifestURL = packageURL.appendingPathComponent("manifest.json")
    let contentURL = packageURL.appendingPathComponent("plugin.wasm")
    try manifestData.write(to: manifestURL)
    try content.write(to: contentURL)
    XCTAssertEqual(chmod(manifestURL.path, 0o400), 0)
    XCTAssertEqual(chmod(contentURL.path, 0o400), 0)

    let ledger = try [
      pluginOwnedArtifact(at: packageURL, kind: .directory),
      pluginOwnedArtifact(at: manifestURL, kind: .file, digest: pluginDigest(manifestData)),
      pluginOwnedArtifact(at: contentURL, kind: .file, digest: pluginDigest(content)),
    ]
    let record = try PluginPackageRecord(
      packageDigest: packageDigest,
      manifest: manifest,
      storagePath: packageURL.path,
      ownershipLedger: ledger,
      lifecycleState: .staged,
      createdBySubjectID: "daemon-control-test-owner",
      createdAt: "2026-08-04T00:00:00Z",
      updatedAt: "2026-08-04T00:00:00Z"
    )
    return try repository.persistVerifiedPackage(record)
  }

  private func pluginOwnedArtifact(
    at url: URL,
    kind: PluginOwnedArtifactKind,
    digest: String? = nil
  ) throws -> PluginOwnedArtifact {
    var metadata = stat()
    guard lstat(url.path, &metadata) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return try PluginOwnedArtifact(
      path: url.path,
      kind: kind,
      deviceID: UInt64(metadata.st_dev),
      inode: UInt64(metadata.st_ino),
      sha256Digest: digest
    )
  }

  private func withPrivateHome(_ body: (URL) throws -> Void) throws {
    let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "hwds-\(UUID().uuidString.prefix(8))",
      isDirectory: true
    )
    try FileManager.default.createDirectory(
      at: home,
      withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700]
    )
    defer { try? FileManager.default.removeItem(at: home) }
    try body(home)
  }
}

private final class DaemonControlTestRuntimeAdapter: RuntimeAdapter, @unchecked Sendable {
  func metadata() async -> RuntimeAdapterMetadata {
    RuntimeAdapterMetadata(
      providerID: .appleContainerCLI,
      adapterName: "DaemonControlTestRuntimeAdapter",
      adapterVersion: "test",
      runtimeName: "test-runtime",
      runtimeVersion: "test",
      supportsMutation: false,
      capabilities: [.readOnlyObservation]
    )
  }

  func capabilities() async throws -> [RuntimeCapability] {
    [.readOnlyObservation]
  }

  func observe(desiredState: DesiredRuntimeState) async throws -> ObservedRuntimeState {
    ObservedRuntimeState(
      projectName: desiredState.projectName,
      services: [],
      adapterMetadata: await metadata()
    )
  }

  func plan(
    desiredState: DesiredRuntimeState,
    observedState: ObservedRuntimeState
  ) async throws -> RuntimePlan {
    RuntimePlan(actions: [])
  }

  func logs(
    for service: ObservedRuntimeService,
    tail: Int
  ) async throws -> RuntimeLogResult {
    RuntimeLogResult(identity: service.identity, text: "", lineLimit: tail)
  }

  func runtimeVersion() async throws -> String {
    "test"
  }

  func execute(
    _ action: PlannedRuntimeAction,
    confirmation: RuntimeMutationConfirmation?
  ) async throws -> RuntimeEvent {
    throw RuntimeAdapterError.mutationUnavailableByPolicy(
      "Daemon control service tests do not authorize runtime mutation."
    )
  }
}

private struct PluginContentIndexFixture: Encodable {
  let schemaVersion: Int
  let contentDigests: [PluginContentDigest]
}

private func pluginDigest(_ data: Data) -> String {
  "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private final class FailOnceAuditRecorder: ControlSecurityAuditRecording, @unchecked Sendable {
  private let lock = NSLock()
  private var attempts = 0
  private var events: [ControlSecurityAuditEvent] = []

  func record(_ event: ControlSecurityAuditEvent) throws -> AuditRecord {
    try event.validate()
    lock.lock()
    defer { lock.unlock() }
    attempts += 1
    if attempts == 1 { throw POSIXError(.EIO) }
    events.append(event)
    return AuditRecord(
      identifier: "restart-recovery-audit",
      segmentID: "segment",
      sequence: UInt64(events.count),
      timestamp: Date(timeIntervalSince1970: 1_785_715_200),
      previousDigest: nil,
      subjectID: event.subjectID,
      requestID: event.requestID,
      target: event.target,
      action: event.action,
      outcome: event.outcome,
      reasonCode: event.reasonCode,
      operationRef: event.operationRef,
      payloadDigest: event.payloadDigest,
      recordDigest: "sha256:" + String(repeating: "d", count: 64),
      signingKeyID: "test-key"
    )
  }

  var recordedEvents: [ControlSecurityAuditEvent] {
    lock.lock()
    defer { lock.unlock() }
    return events
  }
}
