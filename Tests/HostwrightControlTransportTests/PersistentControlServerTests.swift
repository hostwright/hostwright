import Darwin
import Foundation
import HostwrightControlPlane
import HostwrightControlSecurity
import HostwrightCore
import HostwrightState
import XCTest

@testable import HostwrightControlTransport

private final class InputDescriptorObservation: @unchecked Sendable {
  weak var input: OwnedInputDescriptor?
}

final class PersistentControlServerTests: XCTestCase {
  func testListenerRecoversOnlyVerifiedStaleSocket() throws {
    try withTemporaryDirectory { root in
      let path = root.appendingPathComponent("control.sock").path
      let staleDescriptor = try bindSocket(at: path)
      var stale = stat()
      XCTAssertEqual(lstat(path, &stale), 0)
      XCTAssertEqual(Darwin.close(staleDescriptor), 0)

      let recovered = try ControlUnixSocketListener(path: path, recoverStaleSocket: true)
      defer { recovered.closeAndRemoveOwnedSocket() }
      XCTAssertNotEqual(recovered.identity.inode, UInt64(stale.st_ino))

      XCTAssertThrowsError(
        try ControlUnixSocketListener(path: path, recoverStaleSocket: true)
      ) { error in
        XCTAssertEqual(error as? PersistentControlServerError, .socketAlreadyExists)
      }
      var active = stat()
      XCTAssertEqual(lstat(path, &active), 0)
      XCTAssertEqual(UInt64(active.st_ino), recovered.identity.inode)
    }
  }

  func testListenerCreatesSecureSocketAndPreservesInodeSubstitutionOnCleanup() throws {
    try withTemporaryDirectory { root in
      let path = root.appendingPathComponent("control.sock").path
      let listener = try ControlUnixSocketListener(path: path)
      var initial = stat()
      XCTAssertEqual(lstat(path, &initial), 0)
      XCTAssertEqual(initial.st_mode & S_IFMT, S_IFSOCK)
      XCTAssertEqual(initial.st_mode & 0o7777, 0o600)
      XCTAssertEqual(initial.st_uid, geteuid())
      XCTAssertEqual(
        ControlSocketIdentity(device: UInt64(initial.st_dev), inode: UInt64(initial.st_ino)),
        listener.identity
      )
      XCTAssertEqual(unlink(path), 0)
      let replacement = try bindSocket(at: path)
      defer {
        _ = Darwin.close(replacement)
        _ = unlink(path)
      }

      listener.closeAndRemoveOwnedSocket()

      var substituted = stat()
      XCTAssertEqual(lstat(path, &substituted), 0)
      XCTAssertEqual(substituted.st_mode & S_IFMT, S_IFSOCK)
      XCTAssertNotEqual(UInt64(substituted.st_ino), listener.identity.inode)
    }
  }

  func testStreamingHooksRequireCompleteFourHookBundle() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let identity = fixtureIdentity()
    try store.controlIdentities.bootstrap(
      ControlPeerIdentityRecord(
        subjectID: "stream-hook-subject",
        userID: UInt32(geteuid()),
        codeIdentity: identity,
        declaredBySubjectID: "stream-hook-subject",
        declaredAt: "2026-08-03T00:00:00Z",
        updatedAt: "2026-08-03T00:00:00Z"
      )
    )
    let adapter = try SQLiteControlIdentitySecurityAdapter(store: store, sessionLifetime: 600)
    let credentials = RawControlPeerCredentials(
      peerUID: UInt32(geteuid()),
      peerGID: UInt32(getegid()),
      peerPID: getpid(),
      auditEffectiveUID: UInt32(geteuid()),
      auditEffectiveGID: UInt32(getegid()),
      auditPID: getpid(),
      auditPIDVersion: 1,
      auditSessionID: 1,
      auditTokenData: Data(repeating: 7, count: MemoryLayout<audit_token_t>.size)
    )
    let authenticator = ControlPeerAuthenticator(
      policy: try ControlPeerTrustPolicy(
        expectedUserID: UInt32(geteuid()),
        pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
      ),
      credentialReader: FixedCredentialReader(credentials: credentials),
      codeValidator: FixedCodeValidator(identity: identity),
      subjectResolver: adapter,
      sessionStore: adapter
    )
    let repository = ControlRequestRepository(store: store)
    let streamAuthorizer: ControlStreamAuthorizer = { _, _, _, _ in
      ControlStreamAuthorization(
        decision: RBACDecision(
          effect: .allow, ruleIdentifiers: ["test.allow"], reasonCode: "authorization.allowed")
      )
    }
    let streamCursorValidator: ControlStreamCursorValidator = { _, _, _ in }
    let streamReauthorizer: ControlStreamReauthorizer = { _, _, _ in
      RBACDecision(effect: .allow, ruleIdentifiers: ["test.allow"], reasonCode: "authorization.allowed")
    }
    let streamOpener: ControlStreamOpener = { _, _, _, _ in
      ControlStreamProducerHandle(cancel: {})
    }

    func makeServer(
      streamAuthorizer: ControlStreamAuthorizer?,
      streamCursorValidator: ControlStreamCursorValidator?,
      streamReauthorizer: ControlStreamReauthorizer?,
      streamOpener: ControlStreamOpener?
    ) throws -> PersistentControlConnectionServer {
      try PersistentControlConnectionServer(
        authenticator: authenticator,
        requestRepository: repository,
        daemonGeneration: 1,
        socketIdentity: ControlSocketIdentity(device: 31, inode: 37),
        mutatingOperations: [],
        auditRecorder: TestControlAuditRecorder(),
        authorizer: allowingTestControlRequestAuthorizer,
        admissionEvaluator: allowingTestControlAdmissionEvaluator,
        streamAuthorizer: streamAuthorizer,
        streamCursorValidator: streamCursorValidator,
        streamReauthorizer: streamReauthorizer,
        streamOpener: streamOpener,
        handler: { _, request, _ in
          ControlResponseEnvelope(requestID: request.requestID, status: .completed, reasonCode: .completed)
        }
      )
    }

    // Every one of the 14 partial subsets must be rejected; absence and the
    // complete bundle are the only valid server configurations.
    for mask in 0..<16 {
      let result = Result {
        try makeServer(
          streamAuthorizer: mask & 1 == 0 ? nil : streamAuthorizer,
          streamCursorValidator: mask & 2 == 0 ? nil : streamCursorValidator,
          streamReauthorizer: mask & 4 == 0 ? nil : streamReauthorizer,
          streamOpener: mask & 8 == 0 ? nil : streamOpener
        )
      }
      switch (mask, result) {
      case (0, .success), (15, .success):
        break
      case (1...14, .failure(let error)):
        XCTAssertEqual(error as? PersistentControlServerError, .invalidRequest, "mask \(mask)")
      default:
        XCTFail("unexpected stream hook configuration result for mask \(mask): \(result)")
      }
    }
  }

  func testAuthenticatedUnaryBarrierCannotCompleteBeforeSessionPersistence() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let identity = fixtureIdentity()
    try store.controlIdentities.bootstrap(
      ControlPeerIdentityRecord(
        subjectID: "control-test-subject",
        userID: UInt32(geteuid()),
        codeIdentity: identity,
        declaredBySubjectID: "control-test-subject",
        declaredAt: "2026-08-02T20:00:00Z",
        updatedAt: "2026-08-02T20:00:00Z"
      )
    )
    let adapter = try SQLiteControlIdentitySecurityAdapter(store: store, sessionLifetime: 600)
    let persistenceGate = PersistenceGateSessionStore(base: adapter)
    let credentials = RawControlPeerCredentials(
      peerUID: UInt32(geteuid()), peerGID: UInt32(getegid()), peerPID: getpid(),
      auditEffectiveUID: UInt32(geteuid()), auditEffectiveGID: UInt32(getegid()),
      auditPID: getpid(), auditPIDVersion: 1, auditSessionID: 1,
      auditTokenData: Data(repeating: 7, count: MemoryLayout<audit_token_t>.size)
    )
    let authenticator = ControlPeerAuthenticator(
      policy: try ControlPeerTrustPolicy(
        expectedUserID: UInt32(geteuid()),
        pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
      ),
      credentialReader: FixedCredentialReader(credentials: credentials),
      codeValidator: FixedCodeValidator(identity: identity),
      subjectResolver: adapter,
      sessionStore: persistenceGate
    )
    let invocations = InvocationCounter()
    let server = try PersistentControlConnectionServer(
      authenticator: authenticator,
      requestRepository: ControlRequestRepository(store: store),
      daemonGeneration: 1,
      socketIdentity: ControlSocketIdentity(device: 31, inode: 37),
      mutatingOperations: [],
      auditRecorder: TestControlAuditRecorder(),
      authorizer: allowingTestControlRequestAuthorizer,
      admissionEvaluator: allowingTestControlAdmissionEvaluator,
      handler: { _, request, _ in
        invocations.increment()
        return ControlResponseEnvelope(
          requestID: request.requestID,
          status: .completed,
          reasonCode: .completed
        )
      }
    )
    let pair = try socketPair()
    let requestWritten = DispatchSemaphore(value: 0)
    let session = PersistentControlClientSession(
      descriptor: pair.client,
      frameWriter: { data, kind, descriptor, deadline in
        try defaultControlFrameWrite(data, kind, descriptor, deadline)
        requestWritten.signal()
      }
    )
    defer {
      session.close()
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let serverFinished = expectation(description: "server finishes after authenticated barrier")
    DispatchQueue.global().async {
      defer { serverFinished.fulfill() }
      do {
        try server.serve(descriptor: pair.server)
      } catch {
        serverResult.error = error
      }
    }

    try completeAuthentication(descriptor: pair.client)
    session.start()
    let clientResult = ServerResult()
    let barrierFinished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      defer { barrierFinished.signal() }
      do {
        let response = try session.send(
          ControlRequestEnvelope(
            requestID: "gate09-authenticated-session-barrier",
            operation: "capabilities",
            timeoutMilliseconds: 1_000
          )
        )
        guard response.status == .completed else {
          throw AuthenticationBarrierTestError.unexpectedResponse
        }
      } catch {
        clientResult.error = error
      }
    }

    XCTAssertEqual(persistenceGate.persistenceStarted.wait(timeout: .now() + 1), .success)
    XCTAssertEqual(requestWritten.wait(timeout: .now() + 1), .success)
    XCTAssertEqual(barrierFinished.wait(timeout: .now() + 0.1), .timedOut)
    XCTAssertEqual(invocations.value, 0)

    persistenceGate.allowPersistence.signal()
    XCTAssertEqual(barrierFinished.wait(timeout: .now() + 2), .success)
    XCTAssertNil(clientResult.error)
    XCTAssertEqual(invocations.value, 1)
    session.close()
    wait(for: [serverFinished], timeout: 2)
    XCTAssertNil(serverResult.error)
  }

  func testUnaryInputIsReadAfterAuthorizationOnceAndReplayDoesNotConsumeNewBytes() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let identity = fixtureIdentity()
    try store.controlIdentities.bootstrap(
      ControlPeerIdentityRecord(
        subjectID: "control-test-subject",
        userID: UInt32(geteuid()),
        codeIdentity: identity,
        declaredBySubjectID: "control-test-subject",
        declaredAt: "2026-08-02T20:00:00Z",
        updatedAt: "2026-08-02T20:00:00Z"
      )
    )
    let adapter = try SQLiteControlIdentitySecurityAdapter(
      store: store,
      sessionLifetime: 600,
      now: { Date(timeIntervalSince1970: 1_785_715_200) }
    )
    let rawCredentials = RawControlPeerCredentials(
      peerUID: UInt32(geteuid()),
      peerGID: UInt32(getegid()),
      peerPID: getpid(),
      auditEffectiveUID: UInt32(geteuid()),
      auditEffectiveGID: UInt32(getegid()),
      auditPID: getpid(),
      auditPIDVersion: 1,
      auditSessionID: 1,
      auditTokenData: Data(repeating: 7, count: MemoryLayout<audit_token_t>.size)
    )
    let authenticator = ControlPeerAuthenticator(
      policy: try ControlPeerTrustPolicy(
        expectedUserID: UInt32(geteuid()),
        pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
      ),
      credentialReader: FixedCredentialReader(credentials: rawCredentials),
      codeValidator: FixedCodeValidator(identity: identity),
      subjectResolver: adapter,
      sessionStore: adapter
    )
    let invocations = InvocationCounter()
    let repository = ControlRequestRepository(store: store, now: { Date(timeIntervalSince1970: 1_785_715_200) })
    let server = try PersistentControlConnectionServer(
      authenticator: authenticator, requestRepository: repository, daemonGeneration: 1,
      socketIdentity: ControlSocketIdentity(device: 31, inode: 37), mutatingOperations: ["secret.create"],
      requestInputPreparer: { _, request, input, deadline in
        let input = try XCTUnwrap(input)
        try input.bindConsumer("secret.create:exact")
        return try PersistentControlPreparedRequest(request: request, execution: { _, _ in
          XCTAssertEqual(try input.read(maximumBytes: 64, deadline: deadline), Data([0, 77]))
          invocations.increment()
          return ControlResponseEnvelope(requestID: request.requestID, status: .completed, reasonCode: .completed)
        })
      },
      auditRecorder: TestControlAuditRecorder(),
      authorizer: { peer, request, at in
        if request.requestID == "denied-input" {
          return RBACDecision(effect: .deny, ruleIdentifiers: [], reasonCode: "authorization.denied")
        }
        return try allowingTestControlRequestAuthorizer(peer, request, at)
      },
      admissionEvaluator: allowingTestControlAdmissionEvaluator,
      now: { Date(timeIntervalSince1970: 1_785_715_200) },
      handler: { _, _, _ in XCTFail("prepared input execution required"); throw PersistentControlServerError.invalidRequest }
    )
    let pair = try socketPair()
    defer { _ = Darwin.close(pair.client); _ = Darwin.close(pair.server) }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let finished = expectation(description: "input server closes")
    DispatchQueue.global().async {
      defer { finished.fulfill() }
      do { try server.serve(descriptor: pair.server) } catch { serverResult.error = error }
    }
    try completeAuthentication(descriptor: pair.client)
    for (id, bytes, shouldConsume) in [
      ("denied-input", Data("unread-denied".utf8), false),
      ("accepted-input", Data([0, 77]), true),
      ("accepted-input", Data("unread-replay".utf8), false),
    ] {
      let pipe = Pipe()
      try pipe.fileHandleForWriting.write(contentsOf: bytes)
      try pipe.fileHandleForWriting.close()
      let request = ControlRequestEnvelope(requestID: id, operation: "secret.create", timeoutMilliseconds: 1_000, idempotencyKey: id)
      try ControlFrameCodec.write(try ControlPlaneCanonicalJSON.encode(request), kind: .request,
        descriptor: pair.client, inputDescriptor: pipe.fileHandleForReading.fileDescriptor, deadline: deadline())
      let response = try readResponse(descriptor: pair.client)
      XCTAssertEqual(response.status, id == "denied-input" ? .rejected : .completed)
      if !shouldConsume { XCTAssertEqual(try pipe.fileHandleForReading.readToEnd(), bytes) }
    }
    XCTAssertEqual(invocations.value, 1)
    _ = shutdown(pair.client, SHUT_RDWR)
    wait(for: [finished], timeout: 2)
    XCTAssertNil(serverResult.error)
  }

  func testDisconnectCancelsInputWithoutConsumingNextBytesAndDrainsOrdinaryUnary() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let identity = fixtureIdentity()
    try store.controlIdentities.bootstrap(ControlPeerIdentityRecord(
      subjectID: "control-test-subject", userID: UInt32(geteuid()), codeIdentity: identity,
      declaredBySubjectID: "control-test-subject", declaredAt: "2026-08-02T20:00:00Z",
      updatedAt: "2026-08-02T20:00:00Z"
    ))
    let adapter = try SQLiteControlIdentitySecurityAdapter(
      store: store, sessionLifetime: 600,
      now: { Date(timeIntervalSince1970: 1_785_715_200) }
    )
    let credentials = RawControlPeerCredentials(
      peerUID: UInt32(geteuid()), peerGID: UInt32(getegid()), peerPID: getpid(),
      auditEffectiveUID: UInt32(geteuid()), auditEffectiveGID: UInt32(getegid()),
      auditPID: getpid(), auditPIDVersion: 1, auditSessionID: 1,
      auditTokenData: Data(repeating: 7, count: MemoryLayout<audit_token_t>.size)
    )
    let authenticator = ControlPeerAuthenticator(
      policy: try ControlPeerTrustPolicy(expectedUserID: UInt32(geteuid()), pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]),
      credentialReader: FixedCredentialReader(credentials: credentials),
      codeValidator: FixedCodeValidator(identity: identity), subjectResolver: adapter, sessionStore: adapter
    )
    let ordinaryStarted = DispatchSemaphore(value: 0)
    let finishOrdinary = DispatchSemaphore(value: 0)
    let inputStarted = DispatchSemaphore(value: 0)
    let inputFinished = DispatchSemaphore(value: 0)
    let mutations = InvocationCounter()
    let observation = InputDescriptorObservation()
    let server = try PersistentControlConnectionServer(
      authenticator: authenticator,
      requestRepository: ControlRequestRepository(store: store, now: { Date(timeIntervalSince1970: 1_785_715_200) }),
      daemonGeneration: 1, socketIdentity: ControlSocketIdentity(device: 31, inode: 37),
      mutatingOperations: ["secret.create"],
      requestInputPreparer: { _, request, input, deadline in
        if let input {
          observation.input = input
          try input.bindConsumer("secret.create:disconnect")
          return try PersistentControlPreparedRequest(request: request, execution: { _, _ in
            defer { inputFinished.signal() }
            inputStarted.signal()
            _ = try input.read(maximumBytes: 64, deadline: deadline)
            mutations.increment()
            return ControlResponseEnvelope(requestID: request.requestID, status: .completed, reasonCode: .completed)
          })
        }
        return try PersistentControlPreparedRequest(request: request, execution: { _, _ in
          ordinaryStarted.signal()
          guard finishOrdinary.wait(timeout: .now() + 3) == .success else { throw CancellationError() }
          XCTAssertFalse(try XCTUnwrap(HostwrightCancellationContext.token).isCancelled)
          return ControlResponseEnvelope(requestID: request.requestID, status: .completed, reasonCode: .completed)
        })
      },
      auditRecorder: TestControlAuditRecorder(), authorizer: allowingTestControlRequestAuthorizer,
      admissionEvaluator: allowingTestControlAdmissionEvaluator,
      now: { Date(timeIntervalSince1970: 1_785_715_200) },
      handler: { _, _, _ in throw PersistentControlServerError.invalidRequest }
    )
    let pair = try socketPair()
    defer { _ = Darwin.close(pair.client); _ = Darwin.close(pair.server) }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let finished = expectation(description: "disconnected input drained")
    DispatchQueue.global().async {
      defer { finished.fulfill() }
      do { try server.serve(descriptor: pair.server) } catch { serverResult.error = error }
    }
    try completeAuthentication(descriptor: pair.client)
    let ordinary = ControlRequestEnvelope(requestID: "ordinary-halfclose", operation: "status", timeoutMilliseconds: 3_000)
    try writeRequest(try ControlPlaneCanonicalJSON.encode(ordinary), descriptor: pair.client)
    XCTAssertEqual(ordinaryStarted.wait(timeout: .now() + 1), .success)
    let pipe = Pipe()
    let originalFlags = fcntl(pipe.fileHandleForReading.fileDescriptor, F_GETFL)
    let request = ControlRequestEnvelope(requestID: "disconnect-input", operation: "secret.create", timeoutMilliseconds: 3_000, idempotencyKey: "disconnect-input")
    try ControlFrameCodec.write(try ControlPlaneCanonicalJSON.encode(request), kind: .request,
      descriptor: pair.client, inputDescriptor: pipe.fileHandleForReading.fileDescriptor, deadline: deadline())
    XCTAssertEqual(inputStarted.wait(timeout: .now() + 1), .success)
    XCTAssertEqual(shutdown(pair.client, SHUT_WR), 0)
    XCTAssertEqual(inputFinished.wait(timeout: .now() + 1), .success)
    let nextLine = Data("next-shell-line\n".utf8)
    try pipe.fileHandleForWriting.write(contentsOf: nextLine)
    try pipe.fileHandleForWriting.close()
    XCTAssertEqual(try pipe.fileHandleForReading.readToEnd(), nextLine)
    XCTAssertEqual(fcntl(pipe.fileHandleForReading.fileDescriptor, F_GETFL), originalFlags)
    finishOrdinary.signal()
    let response = try readResponse(descriptor: pair.client)
    XCTAssertEqual(response.requestID, ordinary.requestID)
    XCTAssertEqual(response.status, .completed)
    wait(for: [finished], timeout: 2)
    XCTAssertEqual(mutations.value, 0)
    XCTAssertNil(serverResult.error)
    XCTAssertNil(observation.input)
  }

  func testAuthenticatedMutationPersistsBeforeReplyAndIdempotentReplaySkipsHandler() throws {
    try assertMutationReplay(retainsTerminalResponse: true)
  }

  func testAuthenticatedMutationCanReturnEphemeralOutputWithoutReplayingIt() throws {
    try assertMutationReplay(retainsTerminalResponse: false)
  }

  private func assertMutationReplay(retainsTerminalResponse: Bool) throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let identity = fixtureIdentity()
    try store.controlIdentities.bootstrap(
      ControlPeerIdentityRecord(
        subjectID: "control-test-subject",
        userID: UInt32(geteuid()),
        codeIdentity: identity,
        declaredBySubjectID: "control-test-subject",
        declaredAt: "2026-08-02T20:00:00Z",
        updatedAt: "2026-08-02T20:00:00Z"
      )
    )
    let adapter = try SQLiteControlIdentitySecurityAdapter(
      store: store,
      sessionLifetime: 600,
      now: { Date(timeIntervalSince1970: 1_785_715_200) }
    )
    let rawCredentials = RawControlPeerCredentials(
      peerUID: UInt32(geteuid()),
      peerGID: UInt32(getegid()),
      peerPID: getpid(),
      auditEffectiveUID: UInt32(geteuid()),
      auditEffectiveGID: UInt32(getegid()),
      auditPID: getpid(),
      auditPIDVersion: 1,
      auditSessionID: 1,
      auditTokenData: Data(repeating: 7, count: MemoryLayout<audit_token_t>.size)
    )
    let authenticator = ControlPeerAuthenticator(
      policy: try ControlPeerTrustPolicy(
        expectedUserID: UInt32(geteuid()),
        pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
      ),
      credentialReader: FixedCredentialReader(credentials: rawCredentials),
      codeValidator: FixedCodeValidator(identity: identity),
      subjectResolver: adapter,
      sessionStore: adapter
    )
    let invocations = InvocationCounter()
    let repository = ControlRequestRepository(
      store: store,
      now: { Date(timeIntervalSince1970: 1_785_715_200) }
    )
    let server = try PersistentControlConnectionServer(
      authenticator: authenticator,
      requestRepository: repository,
      daemonGeneration: 1,
      socketIdentity: ControlSocketIdentity(device: 31, inode: 37),
      mutatingOperations: ["service.start"],
      requestPreparer: { _, request in
        try PersistentControlPreparedRequest(request: request, retainsTerminalResponse: retainsTerminalResponse)
      },
      auditRecorder: TestControlAuditRecorder(),
      authorizer: allowingTestControlRequestAuthorizer,
      admissionEvaluator: allowingTestControlAdmissionEvaluator,
      now: { Date(timeIntervalSince1970: 1_785_715_200) },
      handler: { _, request, _ in
        invocations.increment()
        XCTAssertEqual(try repository.load(request.requestID)?.status, .accepted)
        return ControlResponseEnvelope(
          requestID: request.requestID,
          status: .completed,
          reasonCode: .completed,
          result: .object(["output": .string("ephemeral fixture output")])
        )
      }
    )
    let pair = try socketPair()
    defer {
      _ = Darwin.close(pair.client)
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let serverFinished = expectation(description: "persistent server exits after peer close")
    DispatchQueue.global().async {
      defer { serverFinished.fulfill() }
      do {
        try server.serve(descriptor: pair.server)
      } catch {
        serverResult.error = error
      }
    }

    try completeAuthentication(descriptor: pair.client)
    let request = ControlRequestEnvelope(
      requestID: "mutation-one",
      operation: "service.start",
      timeoutMilliseconds: 1_000,
      idempotencyKey: "idem-one"
    )
    let requestData = try ControlPlaneCanonicalJSON.encode(request)
    try writeRequest(requestData, descriptor: pair.client)
    let first = try readResponse(descriptor: pair.client)
    XCTAssertEqual(first.status, .completed)
    XCTAssertEqual(first.result, .object(["output": .string("ephemeral fixture output")]))
    XCTAssertTrue(first.operationRef?.hasPrefix("unary:") == true)
    XCTAssertEqual(try repository.load("mutation-one")?.status, .completed)
    XCTAssertEqual(try repository.load("mutation-one")?.responseCanonicalJSON != nil, retainsTerminalResponse)

    try writeRequest(requestData, descriptor: pair.client)
    let replay = try readResponse(descriptor: pair.client)
    XCTAssertEqual(replay.status, .completed)
    XCTAssertEqual(replay.operationRef, first.operationRef)
    XCTAssertEqual(replay.result, retainsTerminalResponse ? first.result : nil)
    XCTAssertEqual(invocations.value, 1)
    XCTAssertEqual(
      try repository.load(subjectID: "control-test-subject", idempotencyKey: "idem-one")?.status,
      .completed)

    _ = Darwin.close(pair.client)
    wait(for: [serverFinished], timeout: 2)
    XCTAssertNil(serverResult.error)
  }

  func testAcceptedMutationRejectionPersistsAsErrorAndReplaysOnProtocol22() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let invocations = InvocationCounter()
    let server = try minimalServer(root: root, handler: { _, request, _ in
      invocations.increment()
      return ControlResponseEnvelope(
        protocolRevision: request.protocolRevision!,
        requestID: request.requestID,
        status: .rejected,
        reasonCode: .internalError,
        error: SanitizedError(code: "mutationFailed", message: "The operation failed.")
      )
    })
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    let repository = ControlRequestRepository(store: store)
    let pair = try socketPair()
    defer {
      _ = Darwin.close(pair.client)
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let serverFinished = expectation(description: "persistent server exits after peer close")
    DispatchQueue.global().async {
      defer { serverFinished.fulfill() }
      do {
        try server.serve(descriptor: pair.server)
      } catch {
        serverResult.error = error
      }
    }

    try completeAuthentication(descriptor: pair.client)
    let request = ControlRequestEnvelope(
      protocolRevision: .current,
      requestID: "mutation-rejected-22",
      operation: "service.start",
      timeoutMilliseconds: 1_000,
      idempotencyKey: "mutation-rejected-22-key"
    )
    let requestData = try ControlPlaneCanonicalJSON.encode(request)
    try writeRequest(requestData, descriptor: pair.client)
    let first = try readResponse(descriptor: pair.client)
    XCTAssertEqual(first.protocolRevision, .current)
    XCTAssertEqual(first.status, .error)
    XCTAssertEqual(first.reasonCode, .internalError)
    XCTAssertEqual(first.error?.code, "mutationFailed")
    let persisted = try XCTUnwrap(repository.load(request.requestID))
    XCTAssertEqual(persisted.status, .error)
    XCTAssertEqual(persisted.operationReference, first.operationRef)
    XCTAssertEqual(
      try JSONDecoder().decode(ControlResponseEnvelope.self, from: XCTUnwrap(persisted.responseCanonicalJSON)),
      first
    )

    try writeRequest(requestData, descriptor: pair.client)
    let replay = try readResponse(descriptor: pair.client)
    XCTAssertEqual(replay, first)
    XCTAssertEqual(invocations.value, 1)
    XCTAssertEqual(
      try repository.load(
        subjectID: "control-test-subject", idempotencyKey: request.idempotencyKey!)?.status,
      .error
    )

    _ = Darwin.close(pair.client)
    wait(for: [serverFinished], timeout: 2)
    XCTAssertNil(serverResult.error)
  }

  func testDifferentRequestIDForSameIdempotencyKeyIsRejectedWithoutInvokingHandler() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let identity = fixtureIdentity()
    try store.controlIdentities.bootstrap(
      ControlPeerIdentityRecord(
        subjectID: "control-test-subject",
        userID: UInt32(geteuid()),
        codeIdentity: identity,
        declaredBySubjectID: "control-test-subject",
        declaredAt: "2026-08-02T20:00:00Z",
        updatedAt: "2026-08-02T20:00:00Z"
      )
    )
    let adapter = try SQLiteControlIdentitySecurityAdapter(
      store: store,
      sessionLifetime: 600,
      now: { Date(timeIntervalSince1970: 1_785_715_200) }
    )
    let rawCredentials = RawControlPeerCredentials(
      peerUID: UInt32(geteuid()),
      peerGID: UInt32(getegid()),
      peerPID: getpid(),
      auditEffectiveUID: UInt32(geteuid()),
      auditEffectiveGID: UInt32(getegid()),
      auditPID: getpid(),
      auditPIDVersion: 1,
      auditSessionID: 1,
      auditTokenData: Data(repeating: 7, count: MemoryLayout<audit_token_t>.size)
    )
    let authenticator = ControlPeerAuthenticator(
      policy: try ControlPeerTrustPolicy(
        expectedUserID: UInt32(geteuid()),
        pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
      ),
      credentialReader: FixedCredentialReader(credentials: rawCredentials),
      codeValidator: FixedCodeValidator(identity: identity),
      subjectResolver: adapter,
      sessionStore: adapter
    )
    let invocations = InvocationCounter()
    let server = try PersistentControlConnectionServer(
      authenticator: authenticator,
      requestRepository: ControlRequestRepository(
        store: store,
        now: { Date(timeIntervalSince1970: 1_785_715_200) }
      ),
      daemonGeneration: 1,
      socketIdentity: ControlSocketIdentity(device: 31, inode: 37),
      mutatingOperations: ["service.start"],
      auditRecorder: TestControlAuditRecorder(),
      authorizer: allowingTestControlRequestAuthorizer,
      admissionEvaluator: allowingTestControlAdmissionEvaluator,
      now: { Date(timeIntervalSince1970: 1_785_715_200) },
      handler: { _, request, _ in
        invocations.increment()
        return ControlResponseEnvelope(
          requestID: request.requestID,
          status: .completed,
          reasonCode: .completed
        )
      }
    )
    let pair = try socketPair()
    defer {
      _ = Darwin.close(pair.client)
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let serverFinished = expectation(description: "persistent server exits after peer close")
    DispatchQueue.global().async {
      defer { serverFinished.fulfill() }
      do {
        try server.serve(descriptor: pair.server)
      } catch {
        serverResult.error = error
      }
    }

    try completeAuthentication(descriptor: pair.client)
    let firstRequest = ControlRequestEnvelope(
      requestID: "idempotency-first",
      operation: "service.start",
      timeoutMilliseconds: 1_000,
      idempotencyKey: "shared-idempotency-key"
    )
    try writeRequest(try ControlPlaneCanonicalJSON.encode(firstRequest), descriptor: pair.client)
    XCTAssertEqual(try readResponse(descriptor: pair.client).status, .completed)

    let conflictingRequest = ControlRequestEnvelope(
      requestID: "idempotency-conflict",
      operation: "service.start",
      timeoutMilliseconds: 1_000,
      idempotencyKey: "shared-idempotency-key"
    )
    try writeRequest(try ControlPlaneCanonicalJSON.encode(conflictingRequest), descriptor: pair.client)
    let conflict = try readResponse(descriptor: pair.client)
    XCTAssertEqual(conflict.requestID, conflictingRequest.requestID)
    XCTAssertEqual(conflict.status, .rejected)
    XCTAssertEqual(conflict.reasonCode, .idempotencyConflict)
    XCTAssertEqual(invocations.value, 1)

    _ = Darwin.close(pair.client)
    wait(for: [serverFinished], timeout: 2)
    XCTAssertNil(serverResult.error)
  }

  func testRevokedSessionPreventsNextPersistentRequestFromInvokingHandler() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let identity = fixtureIdentity()
    try store.controlIdentities.bootstrap(
      ControlPeerIdentityRecord(
        subjectID: "control-test-subject",
        userID: UInt32(geteuid()),
        codeIdentity: identity,
        declaredBySubjectID: "control-test-subject",
        declaredAt: "2026-08-02T20:00:00Z",
        updatedAt: "2026-08-02T20:00:00Z"
      )
    )
    let adapter = try SQLiteControlIdentitySecurityAdapter(
      store: store,
      sessionLifetime: 600,
      now: { Date(timeIntervalSince1970: 1_785_715_200) }
    )
    let sessionStore = ValidationGateSessionStore(base: adapter)
    let rawCredentials = RawControlPeerCredentials(
      peerUID: UInt32(geteuid()),
      peerGID: UInt32(getegid()),
      peerPID: getpid(),
      auditEffectiveUID: UInt32(geteuid()),
      auditEffectiveGID: UInt32(getegid()),
      auditPID: getpid(),
      auditPIDVersion: 1,
      auditSessionID: 1,
      auditTokenData: Data(repeating: 7, count: MemoryLayout<audit_token_t>.size)
    )
    let authenticator = ControlPeerAuthenticator(
      policy: try ControlPeerTrustPolicy(
        expectedUserID: UInt32(geteuid()),
        pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
      ),
      credentialReader: FixedCredentialReader(credentials: rawCredentials),
      codeValidator: FixedCodeValidator(identity: identity),
      subjectResolver: adapter,
      sessionStore: sessionStore
    )
    let invocations = InvocationCounter()
    let server = try PersistentControlConnectionServer(
      authenticator: authenticator,
      requestRepository: ControlRequestRepository(store: store),
      daemonGeneration: 1,
      socketIdentity: ControlSocketIdentity(device: 31, inode: 37),
      mutatingOperations: [],
      auditRecorder: TestControlAuditRecorder(),
      authorizer: allowingTestControlRequestAuthorizer,
      admissionEvaluator: allowingTestControlAdmissionEvaluator,
      handler: { _, request, _ in
        invocations.increment()
        return ControlResponseEnvelope(
          requestID: request.requestID,
          status: .completed,
          reasonCode: .completed
        )
      }
    )
    let pair = try socketPair()
    defer {
      _ = Darwin.close(pair.client)
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let serverFinished = expectation(description: "server rejects revoked persistent session")
    DispatchQueue.global().async {
      defer { serverFinished.fulfill() }
      do {
        try server.serve(descriptor: pair.server)
      } catch {
        serverResult.error = error
      }
    }

    try completeAuthentication(descriptor: pair.client)
    XCTAssertEqual(sessionStore.validationStarted.wait(timeout: .now() + 1), .success)
    let sessionID = try XCTUnwrap(sessionStore.persistedBinding?.sessionID)
    try store.controlIdentities.revoke(
      ControlIdentityRevocationRecord(
        revocationID: "revoke-persistent-session",
        targetKind: .session,
        targetIdentifier: sessionID,
        reason: "persistent session must be invalidated before request handling",
        actorSubjectID: "control-test-subject",
        revokedAt: "2026-08-03T00:00:01Z"
      )
    )
    let request = ControlRequestEnvelope(
      requestID: "request-after-revocation",
      operation: "health.get",
      timeoutMilliseconds: 1_000
    )
    try writeRequest(try ControlPlaneCanonicalJSON.encode(request), descriptor: pair.client)
    sessionStore.allowValidation.signal()

    wait(for: [serverFinished], timeout: 2)
    XCTAssertEqual(serverResult.error as? ControlPeerAuthenticationError, .sessionInactive)
    XCTAssertEqual(invocations.value, 0)
  }

  func testQueuedRevokedSessionCannotInvokeHandler() throws {
    try verifySessionInvalidationBoundary(duringPreparation: false, preparedExecution: false)
  }

  func testQueuedExpiredSessionCannotInvokeHandler() throws {
    try verifySessionInvalidationBoundary(
      duringPreparation: false, preparedExecution: false, expireSession: true
    )
  }

  func testSessionRevokedDuringPreparationCannotInvokeHandler() throws {
    try verifySessionInvalidationBoundary(duringPreparation: true, preparedExecution: false)
  }

  func testSessionRevokedDuringPreparationCannotInvokePreparedExecution() throws {
    try verifySessionInvalidationBoundary(duringPreparation: true, preparedExecution: true)
  }

  private func verifySessionInvalidationBoundary(
    duringPreparation: Bool, preparedExecution: Bool, expireSession: Bool = false
  ) throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let clock = RevocationTestClock()
    let adapter = try SQLiteControlIdentitySecurityAdapter(
      store: store, sessionLifetime: 600, now: { clock.current }
    )
    let sessions = ObservedActiveSessionStore(base: adapter)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let processed = expectation(description: "queued request finished")
    let finished = expectation(description: "connection finished")
    let invocations = InvocationCounter()
    let coordinator: PersistentControlConnectionServer.UnaryRequestCoordinator = { _, operation in
      entered.signal()
      defer { processed.fulfill() }
      guard release.wait(timeout: .now() + 10) == .success else {
        throw PersistentControlServerError.invalidRequest
      }
      return try operation()
    }
    let server = try minimalServer(
      root: root, unaryRequestCoordinator: coordinator, sessionStore: sessions,
      requestPreparer: { peer, request in
        if duringPreparation {
          try store.controlIdentities.revoke(ControlIdentityRevocationRecord(
            revocationID: "revoke-before-execution", targetKind: .session,
            targetIdentifier: peer.binding.sessionID, reason: "execution boundary regression",
            actorSubjectID: "control-test-subject", revokedAt: ISO8601DateFormatter().string(from: Date())
          ))
        }
        if preparedExecution {
          return try PersistentControlPreparedRequest(request: request, execution: { request, _ in
            invocations.increment()
            return ControlResponseEnvelope(
              requestID: request.requestID, status: .completed, reasonCode: .completed
            )
          })
        }
        return try PersistentControlPreparedRequest(request: request)
      },
      handler: { _, request, _ in
        invocations.increment()
        return ControlResponseEnvelope(
          requestID: request.requestID, status: .completed, reasonCode: .completed
        )
      }
    )
    let pair = try socketPair()
    defer {
      release.signal()
      _ = Darwin.close(pair.client)
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    DispatchQueue.global().async {
      defer { finished.fulfill() }
      _ = try? server.serve(descriptor: pair.server)
    }
    try completeAuthentication(descriptor: pair.client)
    XCTAssertEqual(sessions.validated.wait(timeout: .now() + 10), .success)
    let request = ControlRequestEnvelope(
      requestID: "queued-session-invalidation", operation: "service.start",
      timeoutMilliseconds: 10_000, idempotencyKey: "queued-session-invalidation"
    )
    try writeRequest(try ControlPlaneCanonicalJSON.encode(request), descriptor: pair.client)
    XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
    // The reader has validated and returned to waiting for the next frame.
    XCTAssertEqual(sessions.validated.wait(timeout: .now() + 10), .success)
    if expireSession {
      clock.advance(seconds: 601)
    } else if !duringPreparation {
      let session = try XCTUnwrap(store.controlIdentities.listSessions().first)
      try store.controlIdentities.revoke(ControlIdentityRevocationRecord(
        revocationID: "revoke-queued-session", targetKind: .session,
        targetIdentifier: session.sessionID, reason: "queued request regression",
        actorSubjectID: "control-test-subject", revokedAt: ISO8601DateFormatter().string(from: Date())
      ))
    }
    release.signal()
    wait(for: [processed], timeout: 10)
    XCTAssertEqual(invocations.value, 0)
    _ = Darwin.shutdown(pair.client, SHUT_RDWR)
    wait(for: [finished], timeout: 10)
  }

  func testUnaryRequestCoordinatorDefaultsToProcessingRequest() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let invocations = InvocationCounter()
    let server = try minimalServer(root: root, handler: { _, request, _ in
      invocations.increment()
      return ControlResponseEnvelope(
        requestID: request.requestID,
        status: .completed,
        reasonCode: .completed
      )
    })
    let pair = try socketPair()
    defer {
      _ = Darwin.close(pair.client)
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let serverFinished = expectation(description: "default coordinator server exits after peer close")
    DispatchQueue.global().async {
      defer { serverFinished.fulfill() }
      do {
        try server.serve(descriptor: pair.server)
      } catch {
        serverResult.error = error
      }
    }

    try completeAuthentication(descriptor: pair.client)
    let request = ControlRequestEnvelope(
      requestID: "unary-default-coordinator",
      operation: "health.get",
      timeoutMilliseconds: 1_000
    )
    try writeRequest(try ControlPlaneCanonicalJSON.encode(request), descriptor: pair.client)
    let response = try readResponse(descriptor: pair.client)
    XCTAssertEqual(response.requestID, request.requestID)
    XCTAssertEqual(response.status, .completed)
    XCTAssertEqual(invocations.value, 1)

    _ = Darwin.close(pair.client)
    wait(for: [serverFinished], timeout: 2)
    XCTAssertNil(serverResult.error)
  }

  func testUnaryRequestCoordinatorWrapsSynchronousProcessing() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let events = UnaryCoordinatorEventRecorder()
    let coordinator: PersistentControlConnectionServer.UnaryRequestCoordinator = { _, process in
      events.append("before")
      let result = try process()
      events.append("after")
      return result
    }
    let server = try minimalServer(
      root: root,
      unaryRequestCoordinator: coordinator,
      handler: { _, request, _ in
        events.append("handler")
        return ControlResponseEnvelope(
          requestID: request.requestID,
          status: .completed,
          reasonCode: .completed
        )
      }
    )
    let pair = try socketPair()
    defer {
      _ = Darwin.close(pair.client)
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let serverFinished = expectation(description: "coordinated server exits after peer close")
    DispatchQueue.global().async {
      defer { serverFinished.fulfill() }
      do {
        try server.serve(descriptor: pair.server)
      } catch {
        serverResult.error = error
      }
    }

    try completeAuthentication(descriptor: pair.client)
    let request = ControlRequestEnvelope(
      requestID: "unary-coordinator-wraps-processing",
      operation: "health.get",
      timeoutMilliseconds: 1_000
    )
    try writeRequest(try ControlPlaneCanonicalJSON.encode(request), descriptor: pair.client)
    XCTAssertEqual(try readResponse(descriptor: pair.client).status, .completed)
    XCTAssertEqual(events.values, ["before", "handler", "after"])

    _ = Darwin.close(pair.client)
    wait(for: [serverFinished], timeout: 2)
    XCTAssertNil(serverResult.error)
  }

  func testUnaryRequestCoordinatorFailureClosesConnectionWithoutInvokingHandler() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let invocations = InvocationCounter()
    let coordinator: PersistentControlConnectionServer.UnaryRequestCoordinator = { _, _ in
      throw UnaryCoordinatorTestError.rejected
    }
    let server = try minimalServer(
      root: root,
      unaryRequestCoordinator: coordinator,
      handler: { _, request, _ in
        invocations.increment()
        return ControlResponseEnvelope(
          requestID: request.requestID,
          status: .completed,
          reasonCode: .completed
        )
      }
    )
    let pair = try socketPair()
    defer {
      _ = Darwin.close(pair.client)
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let serverFinished = expectation(description: "coordinator failure closes server connection")
    DispatchQueue.global().async {
      defer { serverFinished.fulfill() }
      do {
        try server.serve(descriptor: pair.server)
      } catch {
        serverResult.error = error
      }
    }

    try completeAuthentication(descriptor: pair.client)
    let request = ControlRequestEnvelope(
      requestID: "unary-coordinator-failure",
      operation: "health.get",
      timeoutMilliseconds: 1_000
    )
    try writeRequest(try ControlPlaneCanonicalJSON.encode(request), descriptor: pair.client)
    XCTAssertThrowsError(try readResponse(descriptor: pair.client)) { error in
      XCTAssertEqual(error as? ControlTransportError, .peerClosed)
    }
    wait(for: [serverFinished], timeout: 2)
    XCTAssertNil(serverResult.error)
    XCTAssertEqual(invocations.value, 0)
  }

  func testExpiredRequestDeadlineClosesConnectionWithoutInvokingHandler() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let identity = fixtureIdentity()
    try store.controlIdentities.bootstrap(
      ControlPeerIdentityRecord(
        subjectID: "control-test-subject",
        userID: UInt32(geteuid()),
        codeIdentity: identity,
        declaredBySubjectID: "control-test-subject",
        declaredAt: "2026-08-02T20:00:00Z",
        updatedAt: "2026-08-02T20:00:00Z"
      )
    )
    let adapter = try SQLiteControlIdentitySecurityAdapter(store: store, sessionLifetime: 600)
    let rawCredentials = RawControlPeerCredentials(
      peerUID: UInt32(geteuid()),
      peerGID: UInt32(getegid()),
      peerPID: getpid(),
      auditEffectiveUID: UInt32(geteuid()),
      auditEffectiveGID: UInt32(getegid()),
      auditPID: getpid(),
      auditPIDVersion: 1,
      auditSessionID: 1,
      auditTokenData: Data(repeating: 7, count: MemoryLayout<audit_token_t>.size)
    )
    let authenticator = ControlPeerAuthenticator(
      policy: try ControlPeerTrustPolicy(
        expectedUserID: UInt32(geteuid()),
        pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
      ),
      credentialReader: FixedCredentialReader(credentials: rawCredentials),
      codeValidator: FixedCodeValidator(identity: identity),
      subjectResolver: adapter,
      sessionStore: adapter
    )
    let clock = FixedMonotonicClock(values: [10_000, 1_010_000])
    let invocations = InvocationCounter()
    let server = try PersistentControlConnectionServer(
      authenticator: authenticator,
      requestRepository: ControlRequestRepository(store: store),
      daemonGeneration: 1,
      socketIdentity: ControlSocketIdentity(device: 31, inode: 37),
      mutatingOperations: [],
      auditRecorder: TestControlAuditRecorder(),
      authorizer: allowingTestControlRequestAuthorizer,
      admissionEvaluator: allowingTestControlAdmissionEvaluator,
      monotonicNow: { clock.next() },
      handler: { _, request, _ in
        invocations.increment()
        return ControlResponseEnvelope(
          requestID: request.requestID,
          status: .completed,
          reasonCode: .completed
        )
      }
    )
    let pair = try socketPair()
    defer {
      _ = Darwin.close(pair.client)
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let serverFinished = expectation(description: "server rejects expired request deadline")
    DispatchQueue.global().async {
      defer { serverFinished.fulfill() }
      do {
        try server.serve(descriptor: pair.server)
      } catch {
        serverResult.error = error
      }
    }

    try completeAuthentication(descriptor: pair.client)
    let request = ControlRequestEnvelope(
      requestID: "expired-before-handler",
      operation: "health.get",
      timeoutMilliseconds: 1
    )
    try writeRequest(try ControlPlaneCanonicalJSON.encode(request), descriptor: pair.client)

    wait(for: [serverFinished], timeout: 2)
    XCTAssertNil(serverResult.error)
    XCTAssertEqual(invocations.value, 0)
    XCTAssertThrowsError(
      try ControlFrameCodec.read(
        kind: .response,
        descriptor: pair.client,
        deadline: try ControlTransportDeadline(timeoutMilliseconds: 1_000)
      )
    ) { error in
      XCTAssertEqual(error as? ControlTransportError, .peerClosed)
    }
  }

  func testOversizedFrameClosesConnectionBeforeRequestAllocation() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try minimalServer(root: root)
    let pair = try socketPair()
    defer {
      _ = Darwin.close(pair.client)
      _ = Darwin.close(pair.server)
    }
    try ControlFrameCodec.configureNoSigPipe(descriptor: pair.client)
    let serverResult = ServerResult()
    let finished = expectation(description: "server rejects malformed frame")
    DispatchQueue.global().async {
      defer { finished.fulfill() }
      do {
        try server.serve(descriptor: pair.server)
      } catch {
        serverResult.error = error
      }
    }
    try completeAuthentication(descriptor: pair.client)
    var prefix = UInt32(ControlFrameCodec.maximumRequestBytes + 1).bigEndian
    try withUnsafeBytes(of: &prefix) { bytes in
      try writeRaw(Data(bytes), descriptor: pair.client)
    }
    _ = Darwin.close(pair.client)
    wait(for: [finished], timeout: 2)
    XCTAssertEqual(serverResult.error as? ControlTransportError, .declaredLengthOutOfBounds)
  }

  private func minimalServer(
    root: URL,
    unaryRequestCoordinator: PersistentControlConnectionServer.UnaryRequestCoordinator? = nil,
    sessionStore: (any ControlSessionBindingStoring)? = nil,
    requestPreparer: PersistentControlConnectionServer.RequestPreparer? = nil,
    handler: @escaping PersistentControlConnectionServer.Handler = { _, request, _ in
      ControlResponseEnvelope(
        requestID: request.requestID, status: .completed, reasonCode: .completed)
    }
  ) throws -> PersistentControlConnectionServer {
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let identity = fixtureIdentity()
    try store.controlIdentities.bootstrap(
      ControlPeerIdentityRecord(
        subjectID: "control-test-subject",
        userID: UInt32(geteuid()),
        codeIdentity: identity,
        declaredBySubjectID: "control-test-subject",
        declaredAt: "2026-08-02T20:00:00Z",
        updatedAt: "2026-08-02T20:00:00Z"
      )
    )
    let adapter = try SQLiteControlIdentitySecurityAdapter(store: store, sessionLifetime: 600)
    let credentials = RawControlPeerCredentials(
      peerUID: UInt32(geteuid()), peerGID: UInt32(getegid()), peerPID: getpid(),
      auditEffectiveUID: UInt32(geteuid()), auditEffectiveGID: UInt32(getegid()),
      auditPID: getpid(), auditPIDVersion: 1, auditSessionID: 1,
      auditTokenData: Data(repeating: 7, count: MemoryLayout<audit_token_t>.size)
    )
    let authenticator = ControlPeerAuthenticator(
      policy: try ControlPeerTrustPolicy(
        expectedUserID: UInt32(geteuid()),
        pinnedAdHocCodeDirectoryHashes: [identity.codeDirectoryHash]
      ),
      credentialReader: FixedCredentialReader(credentials: credentials),
      codeValidator: FixedCodeValidator(identity: identity), subjectResolver: adapter,
      sessionStore: sessionStore ?? adapter
    )
    return try PersistentControlConnectionServer(
      authenticator: authenticator,
      requestRepository: ControlRequestRepository(store: store),
      daemonGeneration: 1,
      socketIdentity: ControlSocketIdentity(device: 31, inode: 37),
      mutatingOperations: ["service.start"],
      requestPreparer: requestPreparer,
      unaryRequestCoordinator: unaryRequestCoordinator,
      auditRecorder: TestControlAuditRecorder(),
      authorizer: allowingTestControlRequestAuthorizer,
      admissionEvaluator: allowingTestControlAdmissionEvaluator,
      handler: handler
    )
  }

  private func completeAuthentication(descriptor: Int32) throws {
    let challengeData = try ControlFrameCodec.read(
      kind: .frame,
      descriptor: descriptor,
      deadline: try deadline()
    )
    let challenge = try ControlAuthenticationWireContract.decodeChallenge(challengeData)
    XCTAssertFalse(challenge.credentialProofRequired)
    let response = try ControlPlaneCanonicalJSON.encode(ControlAuthenticationResponse())
    try ControlFrameCodec.write(
      response, kind: .request, descriptor: descriptor, deadline: try deadline())
  }

  private func writeRequest(_ data: Data, descriptor: Int32) throws {
    try ControlFrameCodec.write(
      data, kind: .request, descriptor: descriptor, deadline: try deadline())
  }

  private func readResponse(descriptor: Int32) throws -> ControlResponseEnvelope {
    let data = try ControlFrameCodec.read(
      kind: .response, descriptor: descriptor, deadline: try deadline())
    return try Phase09StrictDecoder.decode(
      ControlResponseEnvelope.self,
      from: data,
      allowedKeys: [
        "apiVersion", "protocolRevision", "requestID", "status", "reasonCode", "operationRef",
        "result", "error",
      ],
      requiredKeys: ["apiVersion", "protocolRevision", "requestID", "status", "reasonCode"]
    )
  }

  private func fixtureIdentity() -> CodeIdentity {
    CodeIdentity(
      signingIdentifier: "hostwright-control",
      codeDirectoryHash: String(repeating: "a", count: 40),
      validationMode: .pinnedAdHoc
    )
  }

  private func deadline() throws -> ControlTransportDeadline {
    try ControlTransportDeadline(timeoutMilliseconds: 1_000)
  }

  private func socketPair() throws -> (client: Int32, server: Int32) {
    var descriptors: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
      throw NSError(domain: "PersistentControlServerTests", code: Int(errno))
    }
    return (descriptors[0], descriptors[1])
  }

  private func bindSocket(at path: String) throws -> Int32 {
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else {
      throw NSError(domain: "PersistentControlServerTests", code: Int(errno))
    }
    var address = sockaddr_un()
    let bytes = Array(path.utf8)
    address.sun_len = UInt8(MemoryLayout<sa_family_t>.size + bytes.count + 1)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
      destination.initializeMemory(as: UInt8.self, repeating: 0)
      destination.copyBytes(from: bytes)
    }
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + 1))
      }
    }
    guard result == 0, chmod(path, 0o600) == 0 else {
      _ = Darwin.close(descriptor)
      throw NSError(domain: "PersistentControlServerTests", code: Int(errno))
    }
    return descriptor
  }

  private func writeRaw(_ data: Data, descriptor: Int32) throws {
    try data.withUnsafeBytes { source in
      guard let base = source.baseAddress else {
        throw NSError(domain: "PersistentControlServerTests", code: 1)
      }
      let count = Darwin.write(descriptor, base, source.count)
      guard count == source.count else {
        throw NSError(domain: "PersistentControlServerTests", code: Int(errno))
      }
    }
  }

  private func temporaryDirectory() throws -> URL {
    let buildDirectory = URL(
      fileURLWithPath: FileManager.default.currentDirectoryPath,
      isDirectory: true
    ).appendingPathComponent(".build", isDirectory: true)
    let candidate = buildDirectory.appendingPathComponent(
      "u-\(UUID().uuidString.prefix(8))",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: buildDirectory, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: candidate, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let resolved = candidate.path.withCString { realpath($0, nil) }
    let pointer = try XCTUnwrap(resolved)
    defer { free(pointer) }
    return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
  }

  private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try body(root)
  }
}

private final class TestControlAuditRecorder: ControlSecurityAuditRecording, @unchecked Sendable {
  private let lock = NSLock()
  private var sequence: UInt64 = 0

  func record(_ event: ControlSecurityAuditEvent) throws -> AuditRecord {
    try event.validate()
    lock.lock()
    sequence += 1
    let current = sequence
    lock.unlock()
    return AuditRecord(
      identifier: "test-audit-\(current)",
      segmentID: "test-segment-\(current)",
      sequence: current,
      timestamp: Date(),
      previousDigest: current == 1 ? nil : "sha256:" + String(repeating: "1", count: 64),
      subjectID: event.subjectID,
      requestID: event.requestID,
      target: event.target,
      action: event.action,
      outcome: event.outcome,
      reasonCode: event.reasonCode,
      operationRef: event.operationRef,
      payloadDigest: event.payloadDigest,
      recordDigest: "sha256:" + String(repeating: "2", count: 64),
      signingKeyID: "test-key"
    )
  }
}

private struct FixedCredentialReader: ControlPeerCredentialReading {
  let credentials: RawControlPeerCredentials

  func read(descriptor _: Int32) throws -> RawControlPeerCredentials { credentials }
}

private struct FixedCodeValidator: ControlPeerCodeValidating {
  let identity: CodeIdentity

  func identity(for _: Data, peerPID _: pid_t) throws -> CodeIdentity { identity }
}

private final class InvocationCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func increment() {
    lock.lock()
    count += 1
    lock.unlock()
  }

  var value: Int {
    lock.lock()
    defer { lock.unlock() }
    return count
  }
}

private final class UnaryCoordinatorEventRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var events: [String] = []

  func append(_ event: String) {
    lock.lock()
    events.append(event)
    lock.unlock()
  }

  var values: [String] {
    lock.lock()
    defer { lock.unlock() }
    return events
  }
}

private enum UnaryCoordinatorTestError: Error {
  case rejected
}

private enum AuthenticationBarrierTestError: Error {
  case persistenceGateTimedOut
  case unexpectedResponse
}

private final class PersistenceGateSessionStore: ControlSessionBindingStoring, @unchecked Sendable {
  let persistenceStarted = DispatchSemaphore(value: 0)
  let allowPersistence = DispatchSemaphore(value: 0)

  private let base: SQLiteControlIdentitySecurityAdapter

  init(base: SQLiteControlIdentitySecurityAdapter) {
    self.base = base
  }

  func persist(_ binding: ControlSessionBinding) throws {
    persistenceStarted.signal()
    guard allowPersistence.wait(timeout: .now() + 2) == .success else {
      throw AuthenticationBarrierTestError.persistenceGateTimedOut
    }
    try base.persist(binding)
  }

  func isActive(sessionID: String, daemonGeneration: UInt64) throws -> Bool {
    try base.isActive(sessionID: sessionID, daemonGeneration: daemonGeneration)
  }
}

private final class ValidationGateSessionStore: ControlSessionBindingStoring, @unchecked Sendable {
  let validationStarted = DispatchSemaphore(value: 0)
  let allowValidation = DispatchSemaphore(value: 0)

  private let base: SQLiteControlIdentitySecurityAdapter
  private let lock = NSLock()
  private var binding: ControlSessionBinding?

  init(base: SQLiteControlIdentitySecurityAdapter) {
    self.base = base
  }

  var persistedBinding: ControlSessionBinding? {
    lock.lock()
    defer { lock.unlock() }
    return binding
  }

  func persist(_ binding: ControlSessionBinding) throws {
    try base.persist(binding)
    lock.lock()
    self.binding = binding
    lock.unlock()
  }

  func isActive(sessionID: String, daemonGeneration: UInt64) throws -> Bool {
    validationStarted.signal()
    guard allowValidation.wait(timeout: .now() + 1) == .success else {
      return false
    }
    return try base.isActive(sessionID: sessionID, daemonGeneration: daemonGeneration)
  }
}

private final class FixedMonotonicClock: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [UInt64]
  private var lastValue: UInt64

  init(values: [UInt64]) {
    precondition(!values.isEmpty)
    self.values = values
    lastValue = values[values.count - 1]
  }

  func next() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    guard !values.isEmpty else { return lastValue }
    lastValue = values.removeFirst()
    return lastValue
  }
}

private final class ServerResult: @unchecked Sendable {
  private let lock = NSLock()
  private var storedError: Error?

  var error: Error? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return storedError
    }
    set {
      lock.lock()
      storedError = newValue
      lock.unlock()
    }
  }
}

private final class ObservedActiveSessionStore: ControlSessionBindingStoring, @unchecked Sendable {
  let validated = DispatchSemaphore(value: 0)
  private let base: SQLiteControlIdentitySecurityAdapter

  init(base: SQLiteControlIdentitySecurityAdapter) { self.base = base }

  func persist(_ binding: ControlSessionBinding) throws { try base.persist(binding) }

  func isActive(sessionID: String, daemonGeneration: UInt64) throws -> Bool {
    let active = try base.isActive(sessionID: sessionID, daemonGeneration: daemonGeneration)
    if active { validated.signal() }
    return active
  }
}

private final class RevocationTestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var instant = Date()

  var current: Date { lock.withLock { instant } }

  func advance(seconds: TimeInterval) {
    lock.withLock { instant = instant.addingTimeInterval(seconds) }
  }
}
