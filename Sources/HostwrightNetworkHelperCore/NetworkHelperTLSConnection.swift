import Foundation
@preconcurrency import Network
@preconcurrency import Security

enum NetworkHelperStreamRead: Sendable {
  case data(Data)
  case end
  case failed
}

final class NetworkHelperTLSConnection: @unchecked Sendable {
  private let connection: NWConnection
  private let queue: DispatchQueue
  private let lock = NSLock()
  private var closed = false
  private var reachedReadEnd = false
  private var pendingRead: DispatchSemaphore?

  init(
    connection: NWConnection,
    label: String
  ) {
    self.connection = connection
    queue = DispatchQueue(
      label: "dev.hostwright.ingress.tls.\(label)",
      qos: .userInitiated
    )
  }

  func start(timeoutMilliseconds: Int64) -> Bool {
    guard timeoutMilliseconds > 0, !isClosed else { return false }
    let completed = DispatchSemaphore(value: 0)
    let result = NetworkHelperLockedValue<Bool?>(nil)
    connection.stateUpdateHandler = { state in
      let resolved: Bool?
      switch state {
      case .ready:
        resolved = true
      case .failed, .cancelled:
        resolved = false
      case .setup, .waiting, .preparing:
        resolved = nil
      @unknown default:
        resolved = false
      }
      guard let resolved else { return }
      let first = result.update {
        guard $0 == nil else { return false }
        $0 = resolved
        return true
      }
      if first {
        completed.signal()
      }
    }
    connection.start(queue: queue)
    guard
      completed.wait(
        timeout: .now() + .milliseconds(Int(timeoutMilliseconds))
      ) == .success
    else {
      cancel()
      return false
    }
    let ready = result.read() == true
    if !ready {
      cancel()
    }
    return ready
  }

  func receive(
    maximumLength: Int,
    timeoutMilliseconds: Int64
  ) -> Data? {
    switch read(maximumLength: maximumLength, timeoutMilliseconds: timeoutMilliseconds) {
    case .data(let data): return data
    case .end, .failed: return nil
    }
  }

  func read(
    maximumLength: Int,
    timeoutMilliseconds: Int64? = nil
  ) -> NetworkHelperStreamRead {
    guard maximumLength > 0, timeoutMilliseconds.map({ $0 > 0 }) != false else {
      return .failed
    }
    let completed = DispatchSemaphore(value: 0)
    let immediate = lock.withLock { () -> NetworkHelperStreamRead? in
      guard !closed, pendingRead == nil else { return .failed }
      guard !reachedReadEnd else { return .end }
      pendingRead = completed
      return nil
    }
    if let immediate { return immediate }
    defer { lock.withLock { pendingRead = nil } }
    let result = NetworkHelperLockedValue<NetworkHelperStreamRead>(.failed)
    connection.receive(
      minimumIncompleteLength: 1,
      maximumLength: maximumLength
    ) { [weak self] data, _, isComplete, error in
      if error == nil {
        if let self, isComplete { lock.withLock { reachedReadEnd = true } }
        if let data, !data.isEmpty {
          result.update { $0 = .data(data) }
        } else {
          result.update { $0 = isComplete ? .end : .data(Data()) }
        }
      }
      completed.signal()
    }
    let deadline = timeoutMilliseconds.map { DispatchTime.now() + .milliseconds(Int($0)) } ?? .distantFuture
    guard completed.wait(timeout: deadline) == .success else {
      cancel()
      return .failed
    }
    return isClosed ? .failed : result.read()
  }

  func send(
    _ data: Data,
    timeoutMilliseconds: Int64
  ) -> Bool {
    guard timeoutMilliseconds > 0, !isClosed else {
      return false
    }
    if data.isEmpty {
      return true
    }
    let completed = DispatchSemaphore(value: 0)
    let succeeded = NetworkHelperLockedValue(false)
    connection.send(
      content: data,
      completion: .contentProcessed { error in
        succeeded.update { $0 = error == nil }
        completed.signal()
      }
    )
    guard
      completed.wait(
        timeout: .now() + .milliseconds(Int(timeoutMilliseconds))
      ) == .success
    else {
      cancel()
      return false
    }
    return succeeded.read()
  }

  func finishSending(timeoutMilliseconds: Int64) -> Bool {
    guard timeoutMilliseconds > 0, !isClosed else {
      return false
    }
    let completed = DispatchSemaphore(value: 0)
    let succeeded = NetworkHelperLockedValue(false)
    connection.send(
      content: nil,
      contentContext: .finalMessage,
      isComplete: true,
      completion: .contentProcessed { error in
        succeeded.update { $0 = error == nil }
        completed.signal()
      }
    )
    guard
      completed.wait(
        timeout: .now() + .milliseconds(Int(timeoutMilliseconds))
      ) == .success
    else {
      cancel()
      return false
    }
    return succeeded.read()
  }

  func cancel(gracefully: Bool = false) {
    lock.lock()
    guard !closed else {
      lock.unlock()
      return
    }
    closed = true
    let reader = pendingRead
    lock.unlock()
    if gracefully {
      connection.cancel()
    } else {
      connection.forceCancel()
    }
    reader?.signal()
  }

  private var isClosed: Bool {
    lock.lock()
    defer { lock.unlock() }
    return closed
  }

  func authenticatedPeerIdentity(
    using provider: NetworkHelperMutualTLSPolicyProvider
  ) -> String? {
    guard
      let metadata = connection.metadata(
        definition: NWProtocolTLS.definition
      ) as? NWProtocolTLS.Metadata
    else {
      return nil
    }
    return provider.consumeAuthenticatedIdentity(
      metadata: metadata.securityProtocolMetadata
    )
  }
}
