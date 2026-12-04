import Synchronization

final class QUICSlots: Sendable {
    private let limit: Int
    private let used = Mutex((total: 0, bulk: 0))

    init(limit: Int) { self.limit = limit }

    func acquire(priority: ClusterLinkStreamPriority = .control) -> QUICSlot? {
        let bulk = priority == .bulk ? 1 : 0
        return used.withLock {
            guard $0.total < limit, $0.bulk + bulk < limit else { return nil }
            $0.total += 1
            $0.bulk += bulk
            return QUICSlot { [self] in
                used.withLock {
                    $0.total -= 1
                    $0.bulk -= bulk
                }
            }
        }
    }
}

final class QUICSlot: Sendable {
    private let releasing: Mutex<(@Sendable () -> Void)?>

    init(_ releasing: @escaping @Sendable () -> Void) { self.releasing = Mutex(releasing) }

    func transfer(to slot: QUICSlot) -> Bool {
        let pending = releasing.withLock {
            let previous = $0
            if previous != nil { $0 = slot.release }
            return previous
        }
        pending?()
        if pending == nil { slot.release() }
        return pending != nil
    }

    func release() {
        let release = releasing.withLock {
            let previous = $0
            $0 = nil
            return previous
        }
        release?()
    }
}

final class QUICPeerStreamCredit: Sendable {
    private let incomingStreamBits: UInt64
    private let onRetire: @Sendable () -> Void
    private let state = Mutex((observed: false, retired: false))

    init(incomingStreamBits: UInt64, onRetire: @escaping @Sendable () -> Void) {
        self.incomingStreamBits = incomingStreamBits
        self.onRetire = onRetire
    }

    func observe(streamID: UInt64) {
        guard streamID & 3 == incomingStreamBits else { return }
        let shouldReturn = state.withLock { state in
            guard !state.observed else { return false }
            state.observed = true
            return state.retired
        }
        if shouldReturn { onRetire() }
    }

    func retire() {
        let shouldReturn = state.withLock { state in
            guard !state.retired else { return false }
            state.retired = true
            return state.observed
        }
        if shouldReturn { onRetire() }
    }
}
