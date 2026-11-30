import Dispatch
import Synchronization

extension HostwrightDaemonControlService {
  static func waitForSchedulerRuntime<T: Sendable>(
    timeoutNanoseconds: UInt64 = schedulerRuntimeMaximumWaitNanoseconds,
    pollNanoseconds: UInt64 = schedulerRuntimePollNanoseconds,
    _ operation: @escaping @Sendable () async throws -> T
  ) throws -> T {
    guard timeoutNanoseconds > 0,
          timeoutNanoseconds <= schedulerRuntimeMaximumWaitNanoseconds,
          pollNanoseconds > 0,
          pollNanoseconds <= timeoutNanoseconds else {
      throw SchedulerRuntimeWaitError.invalidLimit
    }
    let semaphore = DispatchSemaphore(value: 0)
    let box = SchedulerRuntimeResultBox<T>()
    let child = Task {
      do {
        box.store(.success(try await operation()))
      } catch {
        box.store(.failure(error))
      }
      semaphore.signal()
    }
    let start = DispatchTime.now().uptimeNanoseconds
    let (deadline, overflow) = start.addingReportingOverflow(timeoutNanoseconds)
    guard !overflow else {
      child.cancel()
      throw SchedulerRuntimeWaitError.invalidLimit
    }
    while true {
      if Task.isCancelled {
        child.cancel()
        throw SchedulerRuntimeWaitError.cancelled
      }
      let now = DispatchTime.now().uptimeNanoseconds
      guard now < deadline else {
        child.cancel()
        throw SchedulerRuntimeWaitError.timedOut
      }
      let remaining = deadline - now
      let waitNanoseconds = min(remaining, pollNanoseconds)
      if semaphore.wait(
        timeout: .now() + .nanoseconds(Int(waitNanoseconds))
      ) == .success {
        guard let result = box.load() else {
          throw SchedulerRuntimeWaitError.missingResult
        }
        return try result.get()
      }
    }
  }
}

let schedulerRuntimeMaximumWaitNanoseconds: UInt64 = 30_000_000_000
let schedulerRuntimePollNanoseconds: UInt64 = 5_000_000

enum SchedulerRuntimeWaitError: Error, Equatable {
  case cancelled
  case timedOut
  case invalidLimit
  case missingResult
  case runtimeUnavailable
}

private final class SchedulerRuntimeResultBox<T: Sendable>: Sendable {
  private let result = Mutex<Result<T, Error>?>(nil)

  func store(_ result: Result<T, Error>) {
    self.result.withLock { value in
      value = result
    }
  }

  func load() -> Result<T, Error>? {
    result.withLock { $0 }
  }
}
