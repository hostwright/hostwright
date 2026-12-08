import Foundation
import Synchronization

final class QUICActiveStreams: Sendable {
    struct Measurement: Sendable {
        let payloadBytes: UInt64
        let openStreams: UInt32
    }

    struct Registration: Sendable {
        let id: UUID
        let streams: QUICActiveStreams

        func admit() -> Bool { streams.admit(id) }
        func retire() { streams.remove(id) }
        func recordPayload(_ bytes: Int) { streams.recordPayload(bytes) }
    }

    private struct State {
        var closed = false
        var cancellations: [UUID: @Sendable () -> Void] = [:]
        var admitted: Set<UUID> = []
        var payloadBytes: UInt64?
    }

    private let state = Mutex(State())

    func insert(_ id: UUID, cancel: @escaping @Sendable () -> Void) -> Bool {
        state.withLock { state in
            guard !state.closed else { return false }
            state.cancellations[id] = cancel
            return true
        }
    }

    func remove(_ id: UUID) {
        state.withLock {
            $0.cancellations.removeValue(forKey: id)
            $0.admitted.remove(id)
        }
    }

    private func admit(_ id: UUID) -> Bool {
        state.withLock { state in
            guard !state.closed, state.cancellations[id] != nil else { return false }
            state.admitted.insert(id)
            return true
        }
    }

    func beginMeasurements() {
        state.withLock { if !$0.closed && $0.payloadBytes == nil { $0.payloadBytes = 0 } }
    }

    private func recordPayload(_ bytes: Int) {
        state.withLock { state in
            guard !state.closed, let prior = state.payloadBytes else { return }
            let total = prior.addingReportingOverflow(UInt64(bytes))
            state.payloadBytes = total.overflow ? UInt64.max : total.partialValue
        }
    }

    func measurement() -> Measurement? {
        state.withLock { state in
            guard !state.closed, let bytes = state.payloadBytes else { return nil }
            return Measurement(payloadBytes: bytes, openStreams: UInt32(state.admitted.count))
        }
    }

    func endMeasurements() -> UInt64? {
        state.withLock {
            let bytes = $0.payloadBytes
            $0.payloadBytes = nil
            return bytes
        }
    }

    func cancelCurrent() { cancelAll(closing: false) }

    func close() { cancelAll(closing: true) }

    private func cancelAll(closing: Bool) {
        let cancellations = state.withLock { state in
            if closing { state.closed = true }
            let pending = Array(state.cancellations.values)
            state.cancellations.removeAll()
            state.admitted.removeAll()
            return pending
        }
        for cancel in cancellations { cancel() }
    }
}

final class QUICPendingOperation<Value: Sendable>: Sendable {
    private struct State {
        var closed = false
        var completion: (id: UUID, waiter: CheckedContinuation<Value, Error>)?
    }

    private let state = Mutex(State())

    func perform(
        _ start: (_ complete: @escaping @Sendable (Result<Value, Error>) -> Void) -> Void
    ) async throws -> Value {
        let id = UUID()
        return try await withCheckedThrowingContinuation { waiter in
            let accepted = state.withLock { state in
                guard !state.closed, state.completion == nil else { return false }
                state.completion = (id, waiter)
                return true
            }
            guard accepted else {
                waiter.resume(throwing: ClusterQUICLinkError.closed)
                return
            }
            start { result in
                let current = self.state.withLock { state -> CheckedContinuation<Value, Error>? in
                    guard state.completion?.id == id else { return nil }
                    let waiter = state.completion?.waiter
                    state.completion = nil
                    return waiter
                }
                current?.resume(with: result)
            }
        }
    }

    func close() {
        let pending = state.withLock { state in
            state.closed = true
            let waiter = state.completion?.waiter
            state.completion = nil
            return waiter
        }
        pending?.resume(throwing: ClusterQUICLinkError.closed)
    }
}

struct QUICReadiness: Sendable {
    private let events: AsyncThrowingStream<Void, Error>
    private let continuation: AsyncThrowingStream<Void, Error>.Continuation

    init() { (events, continuation) = AsyncThrowingStream.makeStream() }

    func succeed() {
        continuation.yield(())
        continuation.finish()
    }

    func fail(_ error: any Error) { continuation.finish(throwing: error) }

    func wait(timeout: Duration) async throws {
        try await withQUICTimeout(timeout) { try await wait() }
    }

    func wait() async throws {
        var iterator = events.makeAsyncIterator()
        guard try await iterator.next() != nil else { throw ClusterQUICLinkError.closed }
    }
}

final class QUICClosure: Sendable {
    private struct State {
        var askedToCancel = false
        var terminal = false
        var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var isClosing: Bool { state.withLock { $0.askedToCancel || $0.terminal } }

    func cancel(_ action: () -> Void) {
        let first = state.withLock { state in
            guard !state.askedToCancel else { return false }
            state.askedToCancel = true
            return true
        }
        if first { action() }
    }

    func signal() {
        let (waiters, releases) = state.withLock { state in
            state.terminal = true
            let values = Array(state.waiters.values)
            let releases = state.releaseWaiters
            state.waiters.removeAll()
            state.releaseWaiters.removeAll()
            return (values, releases)
        }
        for waiter in waiters { waiter.resume() }
        for waiter in releases { waiter.resume() }
    }

    func wait() async { try? await waitForTerminal() }

    // Closing a port lease must outlive cancellation of the operation that owned it.
    func waitForPortRelease() async {
        await withCheckedContinuation { waiter in
            state.withLock { state in
                if state.terminal { waiter.resume() }
                else { state.releaseWaiters.append(waiter) }
            }
        }
    }

    func waitForTerminal(timeout: Duration = .seconds(2)) async throws {
        try await withQUICTimeout(timeout) {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                    self.state.withLock { state in
                        if state.terminal { waiter.resume() }
                        else if Task.isCancelled { waiter.resume(throwing: CancellationError()) }
                        else { state.waiters[id] = waiter }
                    }
                }
            } onCancel: {
                self.state.withLock { $0.waiters.removeValue(forKey: id) }?.resume(throwing: CancellationError())
            }
        }
    }
}

package func withQUICTimeout<Result: Sendable>(
    _ timeout: Duration, _ operation: @escaping @Sendable () async throws -> Result
) async throws -> Result {
    try await withThrowingTaskGroup(of: Result.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: timeout)
            throw ClusterQUICLinkError.timedOut
        }
        defer { group.cancelAll() }
        guard let value = try await group.next() else { throw ClusterQUICLinkError.closed }
        return value
    }
}

final class QUICAcceptedGroups: Sendable {
    private struct State {
        var accepting = true
        var groups: [UUID: QUICGroup] = [:]
    }

    private let limit: Int
    private let state = Mutex(State())

    init(limit: Int) { self.limit = limit }

    func start(_ group: QUICGroup, id: UUID) throws -> QUICReadiness {
        try state.withLock { state in
            guard state.accepting else { throw ClusterQUICLinkError.closed }
            guard state.groups.count < limit else { throw ClusterQUICLinkError.streamLimit }
            state.groups[id] = group
            return group.start()
        }
    }

    func remove(_ id: UUID) {
        _ = state.withLock { $0.groups.removeValue(forKey: id) }
    }

    func cancel() {
        let groups = state.withLock { state in
            state.accepting = false
            return Array(state.groups.values)
        }
        for group in groups { group.cancel() }
    }

    func drainForPortRelease() async {
        let groups = state.withLock { Array($0.groups.values) }
        await withTaskGroup(of: Void.self) { tasks in
            for group in groups { tasks.addTask { await group.waitForPortRelease() } }
        }
    }
}
