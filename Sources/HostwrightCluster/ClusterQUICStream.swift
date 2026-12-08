import Foundation
import Network
import Synchronization

public actor ClusterQUICStream {
    public static let maximumChunkBytes = 16 * 1_024

    private static let cancellationCode: UInt64 = 0x17

    private struct NativeStream {
        let connection: NWConnection
        var gracefullyFinished = false
    }

    private let native: Mutex<NativeStream?>
    private let slot: QUICSlot
    private let peerCredit: QUICPeerStreamCredit?
    private let activity: @Sendable () async throws -> Void
    private let registration: QUICActiveStreams.Registration
    private let pendingWrite = QUICPendingOperation<Void>()
    private let pendingRead = QUICPendingOperation<(Data?, Bool)>()
    private let terminal = QUICClosure()
    private var sending = false
    private var receiving = false
    private var sendFinished = false
    private var readFinished = false
    private var serviceOperation: Data?
    private var pendingServiceBytes = Data()

    init(
        connection: NWConnection,
        slot: QUICSlot,
        activity: @escaping @Sendable () async throws -> Void,
        peerCredit: QUICPeerStreamCredit?, registration: QUICActiveStreams.Registration
    ) {
        self.native = Mutex(NativeStream(connection: connection))
        self.slot = slot
        self.activity = activity
        self.peerCredit = peerCredit
        self.registration = registration
    }

    /// One reader and one writer may operate concurrently. Each write is bounded.
    public func send(_ bytes: Data, priority: ClusterLinkStreamPriority = .control) async throws {
        guard (1...Self.maximumChunkBytes).contains(bytes.count) else { throw ClusterQUICLinkError.invalidChunkSize }
        if let serviceOperation {
            let payload = serviceOperation + bytes
            try await writeFrame(payload, limit: Self.maximumChunkBytes + serviceOperation.count, priority: priority,
                                 accountedBytes: bytes.count)
            return
        }
        try await send(bytes, context: contentContext(priority: priority))
        registration.recordPayload(bytes.count)
    }

    package func traceServicePayload(operation: UUID) throws {
        guard serviceOperation == nil, !sending, !receiving, !sendFinished else {
            throw ClusterQUICLinkError.invalidNegotiation
        }
        serviceOperation = withUnsafeBytes(of: operation.uuid) { Data($0) }
    }

    public func sendFrame(
        _ payload: Data, maximumPayloadBytes: Int = ClusterQUICStream.maximumChunkBytes,
        priority: ClusterLinkStreamPriority = .control
    ) async throws {
        guard serviceOperation == nil else { throw ClusterQUICLinkError.invalidNegotiation }
        try await writeFrame(payload, limit: maximumPayloadBytes, priority: priority, accountedBytes: payload.count)
    }

    private func writeFrame(_ payload: Data, limit: Int, priority: ClusterLinkStreamPriority, accountedBytes: Int) async throws {
        let header = try ClusterLinkFrame.header(for: payload.count, limit: limit)
        guard !sending else { throw ClusterQUICLinkError.streamBusy }
        sending = true
        defer { sending = false }
        let context = contentContext(priority: priority)
        do {
            try await writeChunk(header, context: context)
            for start in stride(from: payload.startIndex, to: payload.endIndex, by: Self.maximumChunkBytes) {
                let end = min(start + Self.maximumChunkBytes, payload.endIndex)
                try await writeChunk(payload[start..<end], context: context)
            }
            registration.recordPayload(accountedBytes)
        } catch {
            cancel()
            throw error
        }
    }

    public func finishSending() async throws {
        try await send(nil, context: .finalMessage)
    }

    private func send(_ bytes: Data?, context: NWConnection.ContentContext) async throws {
        guard !sending else { throw ClusterQUICLinkError.streamBusy }
        sending = true
        defer { sending = false }
        try await writeChunk(bytes, context: context)
    }

    private func contentContext(priority: ClusterLinkStreamPriority) -> NWConnection.ContentContext {
        NWConnection.ContentContext(identifier: "hostwright-cluster", priority: priority == .control ? 1 : 0)
    }

    private func writeChunk(_ bytes: Data?, context: NWConnection.ContentContext) async throws {
        guard !sendFinished, let connection = native.withLock({ $0?.connection }) else { throw ClusterQUICLinkError.closed }
        try await activity()
        try await withTaskCancellationHandler {
            try await pendingWrite.perform { complete in
                connection.send(content: bytes, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                    if let error { complete(.failure(error)) } else { complete(.success(())) }
                })
            }
        } onCancel: {
            cancel()
        }
        if bytes == nil {
            sendFinished = true
            retireIfFinished()
        }
    }

    /// Returns up to the requested number of bytes, or nil after the peer's FIN.
    public func receive(minimumBytes: Int = 1, maximumBytes: Int = maximumChunkBytes) async throws -> Data? {
        if let serviceOperation {
            return try await receiveServiceBytes(minimumBytes: minimumBytes, maximumBytes: maximumBytes, operation: serviceOperation)
        }
        let bytes = try await read(minimumBytes: minimumBytes, maximumBytes: maximumBytes, reportActivity: true)
        if let bytes { registration.recordPayload(bytes.count) }
        return bytes
    }

    public func receiveFrame(maximumPayloadBytes: Int = ClusterQUICStream.maximumChunkBytes) async throws -> Data? {
        guard serviceOperation == nil else { throw ClusterQUICLinkError.invalidNegotiation }
        try ClusterLinkFrame.validate(limit: maximumPayloadBytes)
        guard !receiving else { throw ClusterQUICLinkError.streamBusy }
        receiving = true
        defer { receiving = false }
        do {
            let payload = try await readFrame(limit: maximumPayloadBytes)
            if let payload { registration.recordPayload(payload.count) }
            return payload
        } catch {
            cancel()
            throw error
        }
    }

    private func receiveServiceBytes(minimumBytes: Int, maximumBytes: Int, operation: Data) async throws -> Data? {
        guard (1...Self.maximumChunkBytes).contains(maximumBytes), (1...maximumBytes).contains(minimumBytes) else {
            throw ClusterQUICLinkError.invalidChunkSize
        }
        try Task.checkCancellation()
        guard readFinished || native.withLock({ $0 != nil }) else { throw ClusterQUICLinkError.closed }
        guard !receiving else { throw ClusterQUICLinkError.streamBusy }
        receiving = true
        defer { receiving = false }
        do {
            while pendingServiceBytes.count < minimumBytes,
                  let frame = try await readFrame(limit: Self.maximumChunkBytes + operation.count) {
                guard frame.count > operation.count, frame.starts(with: operation) else {
                    throw ClusterEnrolledLinkError.unauthorizedPeer
                }
                let bytes = frame.dropFirst(operation.count)
                registration.recordPayload(bytes.count)
                pendingServiceBytes.append(bytes)
            }
            guard !pendingServiceBytes.isEmpty else { return nil }
            let count = min(pendingServiceBytes.count, maximumBytes)
            let result = Data(pendingServiceBytes.prefix(count))
            pendingServiceBytes.removeFirst(count)
            return result
        } catch {
            cancel()
            throw error
        }
    }

    private func readFrame(limit: Int) async throws -> Data? {
        let headerBytes = ClusterLinkFrame.headerBytes
        guard let header = try await readChunk(minimumBytes: headerBytes, maximumBytes: headerBytes, reportActivity: true) else {
            return nil
        }
        let length = try ClusterLinkFrame.payloadLength(header: header, limit: limit)
        var payload = Data()
        while payload.count < length {
            let chunk = min(length - payload.count, Self.maximumChunkBytes)
            guard let bytes = try await readChunk(minimumBytes: chunk, maximumBytes: chunk, reportActivity: true),
                  bytes.count == chunk else { throw ClusterLinkFrameError.truncated }
            payload.append(bytes)
        }
        return payload
    }

    func sendOpenMarker(_ priority: ClusterLinkStreamPriority) async throws {
        try await send(Data([priority.rawValue]), context: contentContext(priority: .control))
        guard admit() else { throw ClusterQUICLinkError.closed }
    }

    nonisolated func admit() -> Bool { registration.admit() }

    func receiveOpenMarker() async throws -> ClusterLinkStreamPriority {
        guard let marker = try await read(minimumBytes: 1, maximumBytes: 1, reportActivity: false)?.first,
              let priority = ClusterLinkStreamPriority(rawValue: marker) else {
            throw ClusterQUICLinkError.invalidNegotiation
        }
        return priority
    }

    private func read(minimumBytes: Int, maximumBytes: Int, reportActivity: Bool) async throws -> Data? {
        guard (1...Self.maximumChunkBytes).contains(maximumBytes), (1...maximumBytes).contains(minimumBytes) else {
            throw ClusterQUICLinkError.invalidChunkSize
        }
        guard !receiving else { throw ClusterQUICLinkError.streamBusy }
        receiving = true
        defer { receiving = false }
        return try await readChunk(minimumBytes: minimumBytes, maximumBytes: maximumBytes, reportActivity: reportActivity)
    }

    private func readChunk(minimumBytes: Int, maximumBytes: Int, reportActivity: Bool) async throws -> Data? {
        if readFinished { return nil }
        guard let connection = native.withLock({ $0?.connection }) else { throw ClusterQUICLinkError.closed }
        let (data, finished) = try await withTaskCancellationHandler {
            try await pendingRead.perform { result in
                connection.receive(minimumIncompleteLength: minimumBytes, maximumLength: maximumBytes) { bytes, context, complete, error in
                    if let error {
                        result(.failure(error))
                    } else if let bytes, !bytes.isEmpty {
                        result(.success((bytes, complete && context?.isFinal == true)))
                    } else if complete {
                        result(.success((nil, true)))
                    } else {
                        result(.failure(ClusterQUICLinkError.unexpectedRead))
                    }
                }
            }
        } onCancel: {
            cancel()
        }
        if reportActivity { try await activity() }
        readFinished = finished
        if finished { retireIfFinished() }
        return data
    }

    private func retireIfFinished() {
        guard sendFinished && readFinished else { return }
        native.withLock { $0?.gracefullyFinished = true }
        registration.retire()
        slot.release()
        peerCredit?.retire()
    }

    func shutdown() async throws {
        cancel()
        try await terminal.waitForTerminal()
    }

    nonisolated func nativeDidTerminate() {
        cancel()
        terminal.signal()
    }

    public nonisolated func cancel() {
        let retired = native.withLock { current in
            let retired = current
            current = nil
            return retired
        }
        guard let retired else { return }
        pendingRead.close()
        pendingWrite.close()
        registration.retire()
        let connection = retired.connection
        if !retired.gracefullyFinished, connection.state == .ready,
           let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata {
            // A bare Network.framework cancellation may leave the peer waiting for stream data.
            metadata.streamApplicationErrorCode = Self.cancellationCode
        }
        connection.cancel()
        slot.release()
    }

    deinit {
        switch (sendFinished, readFinished) {
        case (true, true): break
        default: cancel()
        }
        slot.release()
    }
}
