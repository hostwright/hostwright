import CryptoKit
import Darwin
import Foundation
import HostwrightControlPlane
import HostwrightControlSecurity
import HostwrightState

public enum PersistentControlServerError: Error, Equatable, Sendable {
  case unsafeSocketPath
  case socketAlreadyExists
  case socketCreationFailed
  case socketBindFailed
  case socketListenFailed
  case socketIdentityChanged
  case acceptFailed
  case invalidRequest
  case responseTooLarge
  case persistenceFailed
}

public struct PersistentControlAdmissionEvaluation: Equatable, Sendable {
  public let effectiveRequest: ControlRequestEnvelope
  public let decisions: [AdmissionDecision]
  public let target: String
  public let planHash: String
  public let approvalIdentity: String?
  public let exceptionIDs: [String]
  public let allowed: Bool
  public let reasonCode: String
  public let evaluationDigestSHA256: String
  public let dryRun: Bool

  public init(
    effectiveRequest: ControlRequestEnvelope, decisions: [AdmissionDecision], target: String,
    planHash: String, approvalIdentity: String?, exceptionIDs: [String], allowed: Bool,
    reasonCode: String, evaluationDigestSHA256: String, dryRun: Bool
  ) throws {
    try effectiveRequest.validate()
    try decisions.forEach { try $0.validate() }
    guard !target.isEmpty, target.utf8.count <= 512,
      target.unicodeScalars.allSatisfy({ (32...126).contains(Int($0.value)) }),
      planHash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
      evaluationDigestSHA256.range(
        of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
      !reasonCode.isEmpty, reasonCode.utf8.count <= 128,
      exceptionIDs.count <= 128,
      exceptionIDs == Array(Set(exceptionIDs)).sorted(),
      exceptionIDs.allSatisfy({
        $0.range(of: "^[A-Za-z0-9._:-]{1,128}$", options: .regularExpression) != nil
      }),
      approvalIdentity == nil || (
        !approvalIdentity!.isEmpty && approvalIdentity!.utf8.count <= 128
          && approvalIdentity!.unicodeScalars.allSatisfy({
            (32...126).contains(Int($0.value))
          }))
    else { throw PersistentControlServerError.invalidRequest }
    self.effectiveRequest = effectiveRequest
    self.decisions = decisions
    self.target = target
    self.planHash = planHash
    self.approvalIdentity = approvalIdentity
    self.exceptionIDs = exceptionIDs
    self.allowed = allowed
    self.reasonCode = reasonCode
    self.evaluationDigestSHA256 = evaluationDigestSHA256
    self.dryRun = dryRun
  }
}

public struct ControlSocketIdentity: Equatable, Sendable {
  public let device: UInt64
  public let inode: UInt64

  public init(device: UInt64, inode: UInt64) {
    self.device = device
    self.inode = inode
  }
}

public struct PersistentControlPreparedRequest: @unchecked Sendable {
  public typealias Execution = @Sendable (
    ControlRequestEnvelope, ControlTransportDeadline
  ) throws -> ControlResponseEnvelope

  public let request: ControlRequestEnvelope
  let execution: Execution?
  let cleanup: @Sendable () -> Void

  public init(
    request: ControlRequestEnvelope,
    execution: Execution? = nil,
    cleanup: @escaping @Sendable () -> Void = {}
  ) throws {
    try request.validate()
    self.request = request
    self.execution = execution
    self.cleanup = cleanup
  }
}

public final class ControlUnixSocketListener: @unchecked Sendable {
  public let path: String
  public let identity: ControlSocketIdentity
  public let rootIdentity: ControlSocketIdentity

  private let descriptor: Int32
  private let lock = NSLock()
  private var closed = false

  public init(path: String, recoverStaleSocket: Bool = false) throws {
    let url = URL(fileURLWithPath: path)
    let parent = url.deletingLastPathComponent().path
    let reconstructed = URL(fileURLWithPath: parent, isDirectory: true)
      .appendingPathComponent(url.lastPathComponent).path
    guard path.hasPrefix("/"), path == reconstructed,
      !url.lastPathComponent.isEmpty,
      url.lastPathComponent != ".",
      url.lastPathComponent != "..",
      try Self.canonicalExistingPath(parent) == parent
    else {
      throw PersistentControlServerError.unsafeSocketPath
    }
    var root = stat()
    guard lstat(parent, &root) == 0,
      (root.st_mode & S_IFMT) == S_IFDIR,
      (root.st_mode & 0o7777) == 0o700,
      root.st_uid == geteuid()
    else {
      throw PersistentControlServerError.unsafeSocketPath
    }
    var existing = stat()
    if lstat(path, &existing) == 0 {
      guard recoverStaleSocket else {
        throw PersistentControlServerError.socketAlreadyExists
      }
      try Self.removeVerifiedStaleSocket(path: path, status: existing)
    } else if errno != ENOENT {
      throw PersistentControlServerError.unsafeSocketPath
    }
    let rootIdentity = ControlSocketIdentity(
      device: UInt64(root.st_dev), inode: UInt64(root.st_ino))
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else {
      throw PersistentControlServerError.socketCreationFailed
    }
    var createdIdentity: ControlSocketIdentity?
    do {
      try ControlFrameCodec.configureNoSigPipe(descriptor: descriptor)
      var address = try Self.address(path)
      let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(descriptor, $0, Self.addressLength(path))
        }
      }
      guard bound == 0, chmod(path, 0o600) == 0 else {
        throw PersistentControlServerError.socketBindFailed
      }
      var socket = stat()
      var currentRoot = stat()
      guard lstat(path, &socket) == 0,
        (socket.st_mode & S_IFMT) == S_IFSOCK,
        (socket.st_mode & 0o7777) == 0o600,
        socket.st_uid == geteuid(),
        lstat(parent, &currentRoot) == 0,
        ControlSocketIdentity(
          device: UInt64(currentRoot.st_dev), inode: UInt64(currentRoot.st_ino)
        ) == rootIdentity
      else {
        throw PersistentControlServerError.socketIdentityChanged
      }
      let identity = ControlSocketIdentity(
        device: UInt64(socket.st_dev), inode: UInt64(socket.st_ino))
      createdIdentity = identity
      guard Darwin.listen(descriptor, 128) == 0 else {
        throw PersistentControlServerError.socketListenFailed
      }
      self.path = path
      self.descriptor = descriptor
      self.identity = identity
      self.rootIdentity = rootIdentity
    } catch {
      _ = Darwin.close(descriptor)
      if let createdIdentity {
        Self.removeOwnedSocket(path: path, identity: createdIdentity)
      }
      throw error
    }
  }

  deinit {
    closeAndRemoveOwnedSocket()
  }

  public func accept(timeoutMilliseconds: Int) throws -> Int32 {
    guard timeoutMilliseconds > 0 else {
      throw PersistentControlServerError.acceptFailed
    }
    var pollEntry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    let result = Darwin.poll(&pollEntry, 1, Int32(min(timeoutMilliseconds, Int(Int32.max))))
    guard result > 0, pollEntry.revents & Int16(POLLIN) != 0 else {
      throw PersistentControlServerError.acceptFailed
    }
    let accepted = Darwin.accept(descriptor, nil, nil)
    guard accepted >= 0 else {
      throw PersistentControlServerError.acceptFailed
    }
    do {
      try ControlFrameCodec.configureConnectedSocket(descriptor: accepted)
      return accepted
    } catch {
      _ = Darwin.close(accepted)
      throw error
    }
  }

  public func closeAndRemoveOwnedSocket() {
    lock.lock()
    defer { lock.unlock() }
    guard !closed else { return }
    closed = true
    _ = Darwin.close(descriptor)
    Self.removeOwnedSocket(path: path, identity: identity)
  }

  private static func removeOwnedSocket(path: String, identity: ControlSocketIdentity) {
    var status = stat()
    guard lstat(path, &status) == 0,
      (status.st_mode & S_IFMT) == S_IFSOCK,
      ControlSocketIdentity(device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
        == identity
    else { return }
    _ = unlink(path)
  }

  private static func removeVerifiedStaleSocket(path: String, status: stat) throws {
    guard (status.st_mode & S_IFMT) == S_IFSOCK,
      (status.st_mode & 0o7777) == 0o600,
      status.st_uid == geteuid()
    else {
      throw PersistentControlServerError.unsafeSocketPath
    }
    let pinned = ControlSocketIdentity(
      device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
    let probe = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard probe >= 0 else {
      throw PersistentControlServerError.socketCreationFailed
    }
    defer { _ = Darwin.close(probe) }
    var address = try Self.address(path)
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(probe, $0, Self.addressLength(path))
      }
    }
    if result == 0 {
      throw PersistentControlServerError.socketAlreadyExists
    }
    guard errno == ECONNREFUSED || errno == ENOENT else {
      throw PersistentControlServerError.socketAlreadyExists
    }
    if errno == ENOENT { return }
    var current = stat()
    guard lstat(path, &current) == 0,
      (current.st_mode & S_IFMT) == S_IFSOCK,
      (current.st_mode & 0o7777) == 0o600,
      current.st_uid == geteuid(),
      ControlSocketIdentity(
        device: UInt64(current.st_dev), inode: UInt64(current.st_ino)) == pinned
    else {
      throw PersistentControlServerError.socketIdentityChanged
    }
    guard unlink(path) == 0 else {
      throw PersistentControlServerError.socketIdentityChanged
    }
  }

  private static func canonicalExistingPath(_ path: String) throws -> String {
    guard let resolved = path.withCString({ realpath($0, nil) }) else {
      throw PersistentControlServerError.unsafeSocketPath
    }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  private static func address(_ path: String) throws -> sockaddr_un {
    let bytes = Array(path.utf8)
    guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path)
    else { throw PersistentControlServerError.unsafeSocketPath }
    var address = sockaddr_un()
    address.sun_len = UInt8(MemoryLayout<sa_family_t>.size + bytes.count + 1)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
      destination.initializeMemory(as: UInt8.self, repeating: 0)
      destination.copyBytes(from: bytes)
    }
    return address
  }

  private static func addressLength(_ path: String) -> socklen_t {
    socklen_t(MemoryLayout<sa_family_t>.size + path.utf8.count + 1)
  }
}

public struct PersistentControlConnectionServer: Sendable {
  public typealias Handler =
    @Sendable (
      AuthenticatedControlPeer,
      ControlRequestEnvelope,
      ControlTransportDeadline
    ) throws -> ControlResponseEnvelope
  public typealias Authorizer =
    @Sendable (
      AuthenticatedControlPeer,
      ControlRequestEnvelope,
      Date
    ) throws -> RBACDecision
  public typealias AdmissionEvaluator =
    @Sendable (
      AuthenticatedControlPeer,
      ControlRequestEnvelope,
      Date
    ) throws -> PersistentControlAdmissionEvaluation
  public typealias MutationClassifier =
    @Sendable (ControlRequestEnvelope) throws -> Bool
  public typealias RequestPreparer =
    @Sendable (
      AuthenticatedControlPeer, ControlRequestEnvelope
    ) throws -> PersistentControlPreparedRequest
  public typealias RequestInputPreparer =
    @Sendable (AuthenticatedControlPeer, ControlRequestEnvelope, OwnedInputDescriptor?, ControlTransportDeadline) throws -> PersistentControlPreparedRequest
  public typealias UnaryRequestCoordinator =
    @Sendable (
      ControlRequestEnvelope,
      @Sendable () throws -> (
        response: ControlResponseEnvelope, deadline: ControlTransportDeadline
      )
    ) throws -> (
      response: ControlResponseEnvelope, deadline: ControlTransportDeadline
    )

  private let authenticator: ControlPeerAuthenticator
  private let requestRepository: ControlRequestRepository
  private let daemonGeneration: UInt64
  private let socketIdentity: ControlSocketIdentity
  private let mutatingOperations: Set<String>
  private let requestPreparer: RequestPreparer
  private let requestInputPreparer: RequestInputPreparer?
  private let unaryRequestCoordinator: UnaryRequestCoordinator
  private let mutationClassifier: MutationClassifier
  private let auditRecorder: any ControlSecurityAuditRecording
  private let authorizer: Authorizer
  private let admissionEvaluator: AdmissionEvaluator
  private let streamAuthorizer: ControlStreamAuthorizer?
  private let streamCursorValidator: ControlStreamCursorValidator?
  private let streamOpener: ControlStreamOpener?
  private let streamReauthorizer: ControlStreamReauthorizer?
  private let streamBudget = ControlStreamGlobalBudget()
  private let handler: Handler
  private let now: @Sendable () -> Date
  private let monotonicNow: @Sendable () -> UInt64

  public init(
    authenticator: ControlPeerAuthenticator,
    requestRepository: ControlRequestRepository,
    daemonGeneration: UInt64,
    socketIdentity: ControlSocketIdentity,
    mutatingOperations: Set<String>,
    requestPreparer: RequestPreparer? = nil,
    requestInputPreparer: RequestInputPreparer? = nil,
    unaryRequestCoordinator: UnaryRequestCoordinator? = nil,
    mutationClassifier: MutationClassifier? = nil,
    auditRecorder: any ControlSecurityAuditRecording,
    authorizer: @escaping Authorizer,
    admissionEvaluator: @escaping AdmissionEvaluator = { _, _, _ in
      throw PersistentControlServerError.persistenceFailed
    },
    streamAuthorizer: ControlStreamAuthorizer? = nil,
    streamCursorValidator: ControlStreamCursorValidator? = nil,
    streamReauthorizer: ControlStreamReauthorizer? = nil,
    streamOpener: ControlStreamOpener? = nil,
    now: @escaping @Sendable () -> Date = Date.init,
    monotonicNow: @escaping @Sendable () -> UInt64 = {
      DispatchTime.now().uptimeNanoseconds
    },
    handler: @escaping Handler
  ) throws {
    guard daemonGeneration > 0, daemonGeneration <= UInt64(Int64.max),
      socketIdentity.device > 0, socketIdentity.inode > 0
    else {
      throw PersistentControlServerError.invalidRequest
    }
    let streamHooksPresent = [
      streamAuthorizer != nil,
      streamCursorValidator != nil,
      streamReauthorizer != nil,
      streamOpener != nil,
    ]
    guard streamHooksPresent.allSatisfy({ $0 }) || streamHooksPresent.allSatisfy({ !$0 }) else {
      throw PersistentControlServerError.invalidRequest
    }
    self.authenticator = authenticator
    self.requestRepository = requestRepository
    self.daemonGeneration = daemonGeneration
    self.socketIdentity = socketIdentity
    self.mutatingOperations = mutatingOperations
    self.requestInputPreparer = requestInputPreparer
    self.requestPreparer = requestPreparer ?? { _, request in
      try PersistentControlPreparedRequest(request: request)
    }
    self.unaryRequestCoordinator = unaryRequestCoordinator ?? { _, operation in
      try operation()
    }
    self.mutationClassifier = mutationClassifier ?? { request in
      mutatingOperations.contains(request.operation)
    }
    self.auditRecorder = auditRecorder
    self.authorizer = authorizer
    self.admissionEvaluator = admissionEvaluator
    self.streamAuthorizer = streamAuthorizer
    self.streamCursorValidator = streamCursorValidator
    self.streamReauthorizer = streamReauthorizer
    self.streamOpener = streamOpener
    self.now = now
    self.monotonicNow = monotonicNow
    self.handler = handler
  }

  public func serve(descriptor: Int32) throws {
    let peer = try authenticate(descriptor: descriptor)
    let context = ControlStreamConnectionContext(
      descriptor: descriptor,
      globalBudget: streamBudget,
      validateSession: {
        try authenticator.validateSession(peer.binding, daemonGeneration: daemonGeneration)
      }
    )
    let unary = ControlUnaryDispatcher(
      descriptor: descriptor,
      context: context,
      processor: { request, input in
        try unaryRequestCoordinator(request) {
          try process(peer: peer, request: request, input: input)
        }
      }
    )
    defer {
      unary.cancel()
      context.cancelAll()
    }
    while true {
      do {
        try authenticator.validateSession(peer.binding, daemonGeneration: daemonGeneration)
        try ControlFrameCodec.waitForFrame(descriptor: descriptor)
        let received = try ControlFrameCodec.readWithInputDescriptor(
          kind: .request,
          descriptor: descriptor,
          deadline: try ControlTransportDeadline(
            timeoutMilliseconds: ControlPlaneContract.maximumAuthenticationHandshakeMilliseconds
          )
        )
        if let frame = try? ControlStreamFrameContract.decode(received.payload) {
          guard received.input == nil else {
            received.input?.close()
            throw PersistentControlServerError.invalidRequest
          }
          switch frame.kind {
          case .open:
            guard let streamAuthorizer, let streamCursorValidator, let streamReauthorizer,
              let streamOpener
            else {
              throw PersistentControlServerError.invalidRequest
            }
            try context.open(
              frame: frame,
              peer: peer,
              authorizer: streamAuthorizer,
              cursorValidator: streamCursorValidator,
              reauthorizer: streamReauthorizer,
              opener: streamOpener,
              now: now()
            )
          case .ack, .cancel, .data, .end:
            try context.receiveControl(frame)
          case .heartbeat, .gap, .error:
            throw PersistentControlServerError.invalidRequest
          }
        } else {
          do {
            let request = try Self.decodeRequest(received.payload)
            try unary.submit(request, input: received.input)
          } catch { received.input?.close(); throw error }
        }
      } catch ControlTransportError.peerClosed {
        unary.cancelInputRequests()
        unary.drain()
        context.drainAfterInputHalfClose()
        return
      }
    }
  }

  private func authenticate(descriptor: Int32) throws -> AuthenticatedControlPeer {
    let prepared = try authenticator.prepareAuthentication(
      descriptor: descriptor,
      daemonGeneration: daemonGeneration,
      serverNonce: Data(UUID().uuidString.utf8).base64EncodedString(),
      socketDevice: socketIdentity.device,
      socketInode: socketIdentity.inode
    )
    let deadline = try ControlTransportDeadline(
      timeoutMilliseconds: ControlPlaneContract.maximumAuthenticationHandshakeMilliseconds)
    try ControlFrameCodec.write(
      try ControlPlaneCanonicalJSON.encode(prepared.challenge),
      kind: .frame,
      descriptor: descriptor,
      deadline: deadline
    )
    let responseData = try ControlFrameCodec.read(
      kind: .request,
      descriptor: descriptor,
      deadline: deadline
    )
    let response = try ControlAuthenticationWireContract.decodeResponse(
      responseData,
      for: prepared.challenge
    )
    return try authenticator.completeAuthentication(prepared, response: response)
  }

  private func process(
    peer: AuthenticatedControlPeer,
    request originalRequest: ControlRequestEnvelope,
    input: OwnedInputDescriptor?
  ) throws -> (response: ControlResponseEnvelope, deadline: ControlTransportDeadline) {
    try authenticator.validateSession(peer.binding, daemonGeneration: daemonGeneration)
    let deadline = try ControlTransportDeadline(
      timeoutMilliseconds: originalRequest.timeoutMilliseconds!,
      monotonicNow: monotonicNow
    )
    try deadline.assertActive()
    guard let requestRevision = originalRequest.protocolRevision else {
      throw PersistentControlServerError.invalidRequest
    }
    if !ControlProtocolCompatibility.acceptsRequest(
      operation: originalRequest.operation,
      revision: requestRevision
    ) {
      let requiresClusterRevision = ControlProtocolCompatibility.requiredRevision(for: originalRequest.operation) == .current
      let clusterRevisionMessage = originalRequest.operation == "cluster.init"
        ? "Cluster initialization requires control protocol revision 2.3."
        : "This cluster operation requires control protocol revision 2.3."
      return (
        ControlResponseEnvelope(
          protocolRevision: requestRevision,
          requestID: originalRequest.requestID,
          status: .rejected,
          reasonCode: .unsupportedProtocolRevision,
          error: SanitizedError(
            code: requiresClusterRevision ? "clusterProtocolRevisionRequired" : "schedulerProtocolRevisionRequired",
            message: requiresClusterRevision
              ? clusterRevisionMessage
              : "This scheduler operation requires control protocol revision 2.2 or later."
          )
        ),
        deadline
      )
    }
    if SchedulerControlOperation(rawValue: originalRequest.operation) != nil {
      do {
        switch SchedulerControlOperation(rawValue: originalRequest.operation) {
        case .plan, .simulate:
          _ = try SchedulerControlWireContract.scopedInputData(from: originalRequest.body)
        case .status, .explain:
          _ = try SchedulerControlWireContract.decisionReference(from: originalRequest.body)
        case .apply, .release:
          _ = try SchedulerControlWireContract.workloadMutationData(
            from: originalRequest.body
          )
        case nil:
          throw ContractValidationError.invalid("scheduler operation")
        }
      } catch {
        return (
          ControlResponseEnvelope(
            protocolRevision: requestRevision,
            requestID: originalRequest.requestID,
            status: .rejected,
            reasonCode: .invalidRequest,
            error: SanitizedError(
              code: "schedulerInvalidRequest",
              message: "The scheduler operation was rejected safely."
            )
          ),
          deadline
        )
      }
    }
    guard input == nil || requestInputPreparer != nil else { throw PersistentControlServerError.invalidRequest }
    let prepared = try requestInputPreparer?(peer, originalRequest, input, deadline)
      ?? requestPreparer(peer, originalRequest)
    defer { prepared.cleanup() }
    var effectivePrepared: PersistentControlPreparedRequest?
    defer { effectivePrepared?.cleanup() }
    var preparedExecution = prepared.execution
    let request = prepared.request
    guard request.apiVersion == originalRequest.apiVersion,
      request.protocolRevision == originalRequest.protocolRevision,
      request.requestID == originalRequest.requestID,
      request.operation == originalRequest.operation,
      request.timeoutMilliseconds == originalRequest.timeoutMilliseconds,
      request.idempotencyKey == originalRequest.idempotencyKey
    else { throw PersistentControlServerError.invalidRequest }
    try deadline.assertActive()
    let isMutation = try mutationClassifier(request)
    let authorization: RBACDecision
    do {
      authorization = try authorizer(
        peer,
        request,
        now()
      )
      try authorization.validate()
    } catch {
      throw PersistentControlServerError.invalidRequest
    }
    let canonicalAuthorization = try ControlPlaneCanonicalJSON.encode(authorization)
    let authorizationDigest = SHA256.hash(data: canonicalAuthorization)
      .map { String(format: "%02x", $0) }.joined()
    let persistReadOnlyAuthorizationAudit = authorization.effect != .allow
      || !Self.isObservationOperation(request.operation)
    if isMutation || persistReadOnlyAuthorizationAudit {
      do {
        try recordAudit(
          peer: peer,
          request: request,
          action: .authorization,
          outcome: authorization.effect.rawValue,
          reasonCode: authorization.reasonCode,
          operationRef: nil,
          payloadDigest: "sha256:\(authorizationDigest)",
          stage: "authorization-\(authorizationDigest)"
        )
      } catch {
        if isMutation { throw error }
      }
    }
    guard authorization.effect == .allow else {
      return (
        ControlResponseEnvelope(
          protocolRevision: requestRevision,
          requestID: request.requestID,
          status: .rejected,
          reasonCode: .unauthorized,
          error: SanitizedError(
            code: "authorizationDenied",
            message: "The authenticated subject is not authorized for this operation."
          )
        ),
        deadline
      )
    }
    var effectiveRequest = request
    var admission: PersistentControlAdmissionEvaluation?
    var durableMutationOperationReference: String?
    if isMutation {
      let evaluated: PersistentControlAdmissionEvaluation
      do {
        evaluated = try admissionEvaluator(peer, request, now())
        guard evaluated.effectiveRequest.requestID == request.requestID,
          evaluated.effectiveRequest.apiVersion == request.apiVersion,
          evaluated.effectiveRequest.protocolRevision == request.protocolRevision,
          evaluated.effectiveRequest.operation == request.operation,
          evaluated.effectiveRequest.timeoutMilliseconds == request.timeoutMilliseconds,
          evaluated.effectiveRequest.idempotencyKey == request.idempotencyKey
        else { throw PersistentControlServerError.invalidRequest }
      } catch {
        try recordAudit(
          peer: peer, request: request, action: .admission, outcome: "error",
          reasonCode: "admission.policy-failed", operationRef: nil,
          payloadDigest: "sha256:" + Self.digest(Data("admission.policy-failed".utf8)),
          stage: "admission-failed"
        )
        return (
          ControlResponseEnvelope(
            protocolRevision: requestRevision,
            requestID: request.requestID, status: .rejected,
            reasonCode: .admissionDenied,
            error: SanitizedError(
              code: "admissionFailedClosed",
              message: "Admission policy evaluation did not complete safely.")),
          deadline)
      }
      let policyDigest = try Self.digest(
        ControlPlaneCanonicalJSON.encode(evaluated.decisions))
      try recordAudit(
        peer: peer, request: request, action: .admission,
        outcome: evaluated.allowed ? "allowed" : "denied",
        reasonCode: evaluated.reasonCode, operationRef: nil,
        payloadDigest: "sha256:\(evaluated.evaluationDigestSHA256)",
        stage: "admission-\(evaluated.evaluationDigestSHA256)",
        policyRef: "sha256:\(policyDigest)", planRef: "sha256:\(evaluated.planHash)",
        approvalRef: evaluated.approvalIdentity)
      guard evaluated.allowed else {
        return (
          ControlResponseEnvelope(
            protocolRevision: requestRevision,
            requestID: request.requestID, status: .rejected,
            reasonCode: .admissionDenied,
            error: SanitizedError(
              code: "admissionDenied",
              message: "Admission policy denied the requested mutation.")),
          deadline)
      }
      if evaluated.effectiveRequest != request {
        let canonical = try requestInputPreparer?(peer, evaluated.effectiveRequest, input, deadline)
          ?? requestPreparer(peer, evaluated.effectiveRequest)
        guard canonical.request == evaluated.effectiveRequest else {
          canonical.cleanup()
          throw PersistentControlServerError.invalidRequest
        }
        effectivePrepared = canonical
        preparedExecution = canonical.execution
      }
      let authoritativeEffectiveRequest = effectivePrepared?.request
        ?? evaluated.effectiveRequest
      let effectiveAuthorization: RBACDecision
      do {
        effectiveAuthorization = try authorizer(peer, authoritativeEffectiveRequest, now())
        try effectiveAuthorization.validate()
      } catch {
        throw PersistentControlServerError.invalidRequest
      }
      let effectiveAuthorizationData = try ControlPlaneCanonicalJSON.encode(
        effectiveAuthorization)
      let effectiveAuthorizationDigest = Self.digest(effectiveAuthorizationData)
      try recordAudit(
        peer: peer, request: request, action: .authorization,
        outcome: effectiveAuthorization.effect.rawValue,
        reasonCode: effectiveAuthorization.reasonCode, operationRef: nil,
        payloadDigest: "sha256:\(effectiveAuthorizationDigest)",
        stage: "effective-authorization-\(effectiveAuthorizationDigest)",
        policyRef: "sha256:\(policyDigest)", planRef: "sha256:\(evaluated.planHash)",
        approvalRef: evaluated.approvalIdentity)
      guard effectiveAuthorization.effect == .allow else {
        return (
          ControlResponseEnvelope(
            protocolRevision: requestRevision,
            requestID: request.requestID, status: .rejected,
            reasonCode: .unauthorized,
            error: SanitizedError(
              code: "effectiveAuthorizationDenied",
              message: "The admitted mutation exceeds the subject's effective authority.")),
          deadline)
      }
      effectiveRequest = authoritativeEffectiveRequest
      guard try mutationClassifier(effectiveRequest) == isMutation else {
        throw PersistentControlServerError.invalidRequest
      }
      admission = evaluated
      if evaluated.dryRun {
        let result = try Self.controlPlaneValue(
          AdmissionDryRunResult(
            effectiveRequest: evaluated.effectiveRequest,
            decisions: evaluated.decisions,
            target: evaluated.target,
            planHash: evaluated.planHash,
            exceptionIDs: evaluated.exceptionIDs,
            evaluationDigestSHA256: evaluated.evaluationDigestSHA256))
        return (
          ControlResponseEnvelope(
            protocolRevision: requestRevision,
            requestID: request.requestID, status: .completed,
            reasonCode: .completed, result: result),
          deadline)
      }
    }
    if isMutation {
      let acceptedAt = now()
      let timestamp = ISO8601DateFormatter().string(from: acceptedAt)
      let canonicalRequest = try ControlPlaneCanonicalJSON.encode(
        PersistedMutationBinding(
          originalRequest: request, effectiveRequest: effectiveRequest,
          admissionEvaluationDigestSHA256: admission!.evaluationDigestSHA256,
          admissionPlanHash: admission!.planHash,
          exceptionIDs: admission!.exceptionIDs))
      let digest = Self.digest(canonicalRequest)
      let operationReference = "unary:\(Self.digest(Data("\(peer.binding.subject.identifier):\(request.requestID):\(digest)".utf8)))"
      durableMutationOperationReference = operationReference
      let submission = ControlRequestSubmission(
        request: ControlRequestRecord(
          requestID: request.requestID,
          subjectID: peer.binding.subject.identifier,
          idempotencyKey: request.idempotencyKey,
          requestDigestSHA256: digest,
          status: .accepted,
          operationReference: operationReference,
          createdAt: timestamp,
          updatedAt: timestamp
        ),
        idempotencyExpiresAt: request.idempotencyKey == nil
          ? nil
          : ISO8601DateFormatter().string(
            from: acceptedAt.addingTimeInterval(24 * 60 * 60))
      )
      do {
        switch try requestRepository.recordOrReplay(submission) {
        case .replayed(let record):
          let replay = try Self.replayResponse(
            record, expectedRevision: requestRevision)
          if record.status == .accepted {
            try recordAudit(
              peer: peer,
              request: request,
              action: .request,
              outcome: "accepted",
              reasonCode: ControlReasonCode.accepted.rawValue,
              operationRef: record.operationReference,
              payloadDigest: "sha256:\(digest)",
              stage: "accepted"
            )
            if record.operationReference != nil {
              try recordResponseAudit(
                peer: peer,
                request: request,
                response: replay,
                stage: "operation-accepted"
              )
            }
          }
          return (replay, deadline)
        case .created:
          try recordAudit(
            peer: peer,
            request: request,
            action: .request,
            outcome: "accepted",
            reasonCode: ControlReasonCode.accepted.rawValue,
            operationRef: operationReference,
            payloadDigest: "sha256:\(digest)",
            stage: "accepted"
          )
          break
        }
      } catch let error as StateStoreError {
        guard case .invalidRecord = error else { throw error }
        if try requestRepository.load(request.requestID) == nil {
          try requestRepository.recordRejectedConflict(
            ControlRequestRecord(
              requestID: request.requestID,
              subjectID: peer.binding.subject.identifier,
              idempotencyKey: nil,
              requestDigestSHA256: digest,
              status: .rejected,
              createdAt: timestamp,
              updatedAt: timestamp
            )
          )
        }
        try recordAudit(
          peer: peer,
          request: request,
          action: .request,
          outcome: "rejected",
          reasonCode: ControlReasonCode.idempotencyConflict.rawValue,
          operationRef: nil,
          payloadDigest: "sha256:\(digest)",
          stage: "idempotency-conflict"
        )
        return (
          ControlResponseEnvelope(
            protocolRevision: requestRevision,
            requestID: request.requestID,
            status: .rejected,
            reasonCode: .idempotencyConflict,
            error: SanitizedError(
              code: "idempotencyConflict",
              message: "The idempotency key or request identifier is already bound."
            )
          )
        , deadline)
      }
    }
    try deadline.assertActive()
    var response: ControlResponseEnvelope
    do {
      try authenticator.validateSession(peer.binding, daemonGeneration: daemonGeneration)
      let inputRequest = effectiveRequest
      input?.setAuthorizationCheck {
        try authenticator.validateSession(peer.binding, daemonGeneration: daemonGeneration)
        let decision = try authorizer(peer, inputRequest, now())
        try decision.validate()
        guard decision.effect == .allow else { throw PersistentControlServerError.invalidRequest }
      }
      if let execution = preparedExecution {
        response = try execution(effectiveRequest, deadline)
      } else {
        response = try handler(peer, effectiveRequest, deadline)
      }
    } catch {
      response = ControlResponseEnvelope(
        protocolRevision: requestRevision,
        requestID: request.requestID,
        status: .error,
        reasonCode: .internalError,
        error: SanitizedError(
          code: "operationFailed",
          message: "The control operation did not complete."
        )
      )
    }
    response = Self.echo(response, protocolRevision: requestRevision)
    if isMutation {
      guard let durableMutationOperationReference else {
        throw PersistentControlServerError.persistenceFailed
      }
      if let returnedReference = response.operationRef,
        returnedReference != durableMutationOperationReference
      {
        throw PersistentControlServerError.persistenceFailed
      }
      // Accepted rejections persist as errors so their operation reference remains durable
      // for replay and restart recovery; pre-admission denials return above unchanged.
      response = ControlResponseEnvelope(
        apiVersion: response.apiVersion,
        protocolRevision: requestRevision,
        requestID: response.requestID,
        status: response.status == .rejected ? .error : response.status,
        reasonCode: response.reasonCode,
        operationRef: durableMutationOperationReference,
        result: response.result,
        error: response.error
      )
    }
    try deadline.assertActive()
    try response.validate()
    if isMutation, response.status == .accepted {
      guard let operationReference = response.operationRef else {
        throw PersistentControlServerError.persistenceFailed
      }
      do {
        _ = try requestRepository.recordAcceptedOperationReference(
          requestID: request.requestID,
          operationReference: operationReference,
          responseCanonicalJSON: try ControlPlaneCanonicalJSON.encode(response),
          updatedAt: ISO8601DateFormatter().string(from: now())
        )
      } catch {
        throw PersistentControlServerError.persistenceFailed
      }
      try recordResponseAudit(
        peer: peer,
        request: request,
        response: response,
        stage: "operation-accepted"
      )
    } else if isMutation {
      let canonicalResponse = try ControlPlaneCanonicalJSON.encode(response)
      let responseDigest = SHA256.hash(data: canonicalResponse)
        .map { String(format: "%02x", $0) }.joined()
      try recordAudit(
        peer: peer,
        request: request,
        action: .operation,
        outcome: response.status.rawValue,
        reasonCode: response.reasonCode.rawValue,
        operationRef: response.operationRef,
        payloadDigest: "sha256:\(responseDigest)",
        stage: "terminal"
      )
      let status: ControlRequestStatus
      switch response.status {
      case .completed: status = .completed
      case .rejected: status = .rejected
      case .error: status = .error
      case .accepted: status = .accepted
      }
      do {
        _ = try requestRepository.updateTerminal(
          requestID: request.requestID,
          status: status,
          operationReference: response.operationRef,
          responseCanonicalJSON: canonicalResponse,
          updatedAt: ISO8601DateFormatter().string(from: now())
        )
      } catch {
        throw PersistentControlServerError.persistenceFailed
      }
    }
    return (response, deadline)
  }

  private func recordResponseAudit(
    peer: AuthenticatedControlPeer,
    request: ControlRequestEnvelope,
    response: ControlResponseEnvelope,
    stage: String
  ) throws {
    let canonicalResponse = try ControlPlaneCanonicalJSON.encode(response)
    let responseDigest = SHA256.hash(data: canonicalResponse)
      .map { String(format: "%02x", $0) }.joined()
    try recordAudit(
      peer: peer,
      request: request,
      action: .operation,
      outcome: response.status.rawValue,
      reasonCode: response.reasonCode.rawValue,
      operationRef: response.operationRef,
      payloadDigest: "sha256:\(responseDigest)",
      stage: stage
    )
  }

  private static func isObservationOperation(_ operation: String) -> Bool {
    ["metrics", "traces"].contains(operation)
  }

  private func recordAudit(
    peer: AuthenticatedControlPeer,
    request: ControlRequestEnvelope,
    action: AuditAction,
    outcome: String,
    reasonCode: String,
    operationRef: String?,
    payloadDigest: String,
    stage: String,
    policyRef: String? = nil,
    planRef: String? = nil,
    approvalRef: String? = nil
  ) throws {
    do {
      try auditRecorder.record(
        ControlSecurityAuditEvent(
          subjectID: peer.binding.subject.identifier,
          requestID: request.requestID,
          target: request.operation,
          action: action,
          outcome: outcome,
          reasonCode: reasonCode,
          policyRef: policyRef,
          planRef: planRef,
          approvalRef: approvalRef,
          operationRef: operationRef,
          payloadDigest: payloadDigest,
          deduplicationKey: "control:\(request.requestID):\(stage)"
        )
      )
    } catch {
      throw PersistentControlServerError.persistenceFailed
    }
  }

  private func write(
    _ response: ControlResponseEnvelope,
    descriptor: Int32,
    deadline: ControlTransportDeadline
  ) throws {
    let data = try ControlPlaneCanonicalJSON.encode(response)
    guard data.count <= ControlPlaneContract.maximumResponseOrFrameBytes else {
      throw PersistentControlServerError.responseTooLarge
    }
    try ControlFrameCodec.write(
      data,
      kind: .response,
      descriptor: descriptor,
      deadline: deadline
    )
  }

  private static func decodeRequest(_ data: Data) throws -> ControlRequestEnvelope {
    let request = try Phase09StrictDecoder.decode(
      ControlRequestEnvelope.self,
      from: data,
      allowedKeys: [
        "apiVersion", "protocolRevision", "requestID", "operation",
        "timeoutMilliseconds", "idempotencyKey", "body",
      ],
      requiredKeys: [
        "apiVersion", "protocolRevision", "requestID", "operation", "timeoutMilliseconds",
      ]
    )
    try request.validate()
    guard let protocolRevision = request.protocolRevision,
      ControlProtocolCompatibility.supportsRequestRevision(protocolRevision),
      request.requestID.range(
        of: "^[A-Za-z0-9._:-]{1,128}$", options: .regularExpression) != nil,
      request.operation.range(
        of: "^[A-Za-z0-9._:-]{1,128}$", options: .regularExpression) != nil
    else { throw PersistentControlServerError.invalidRequest }
    return request
  }

  private struct PersistedMutationBinding: Codable {
    let originalRequest: ControlRequestEnvelope
    let effectiveRequest: ControlRequestEnvelope
    let admissionEvaluationDigestSHA256: String
    let admissionPlanHash: String
    let exceptionIDs: [String]
  }

  private struct AdmissionDryRunResult: Codable {
    let effectiveRequest: ControlRequestEnvelope
    let decisions: [AdmissionDecision]
    let target: String
    let planHash: String
    let exceptionIDs: [String]
    let evaluationDigestSHA256: String
  }

  private static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func controlPlaneValue<T: Encodable>(
    _ value: T
  ) throws -> ControlPlaneJSONValue {
    try JSONDecoder().decode(
      ControlPlaneJSONValue.self,
      from: ControlPlaneCanonicalJSON.encode(value))
  }

  private static func echo(
    _ response: ControlResponseEnvelope,
    protocolRevision: ControlProtocolRevision
  ) -> ControlResponseEnvelope {
    ControlResponseEnvelope(
      apiVersion: response.apiVersion,
      protocolRevision: protocolRevision,
      requestID: response.requestID,
      status: response.status,
      reasonCode: response.reasonCode,
      operationRef: response.operationRef,
      result: response.result,
      error: response.error
    )
  }

  private static func replayResponse(
    _ record: ControlRequestRecord,
    expectedRevision: ControlProtocolRevision
  ) throws
    -> ControlResponseEnvelope
  {
    if let canonical = record.responseCanonicalJSON {
      let response = try JSONDecoder().decode(ControlResponseEnvelope.self, from: canonical)
      try response.validate()
      guard response.protocolRevision == expectedRevision else {
        throw PersistentControlServerError.persistenceFailed
      }
      guard try ControlPlaneCanonicalJSON.encode(response) == canonical else {
        throw PersistentControlServerError.persistenceFailed
      }
      return response
    }
    let status: ControlResponseStatus
    let reason: ControlReasonCode
    switch record.status {
    case .accepted:
      status = .accepted
      reason = .accepted
    case .completed:
      status = .completed
      reason = .completed
    case .rejected:
      status = .rejected
      reason = .conflict
    case .error:
      status = .error
      reason = .internalError
    }
    return ControlResponseEnvelope(
      protocolRevision: expectedRevision,
      requestID: record.requestID,
      status: status,
      reasonCode: reason,
      operationRef: record.operationReference,
      error: status == .rejected || status == .error
        ? SanitizedError(code: "durableReplay", message: "The durable request is terminal.")
        : nil
    )
  }
}
