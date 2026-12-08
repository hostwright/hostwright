import Foundation

enum ClusterHandshakeFrame {
    static let operationBytes = MemoryLayout<uuid_t>.size

    static func encode(_ payload: Data, operation: UUID?) -> Data {
        guard let operation else { return payload }
        return withUnsafeBytes(of: operation.uuid) { Data($0) + payload }
    }

    static func decodeTraced(_ frame: Data) throws -> (operation: UUID, payload: Data) {
        guard frame.count > operationBytes else { throw ClusterEnrolledLinkError.invalidHandshake }
        let operation = frame.prefix(operationBytes).withUnsafeBytes {
            UUID(uuid: $0.loadUnaligned(as: uuid_t.self))
        }
        return (operation, Data(frame.dropFirst(operationBytes)))
    }

    static func send(_ payload: Data, operation: UUID?, to stream: ClusterQUICStream, limit: Int) async throws {
        try await stream.sendFrame(encode(payload, operation: operation), maximumPayloadBytes: frameLimit(limit, traced: operation != nil))
    }

    static func receive(from stream: ClusterQUICStream, operation: UUID?, limit: Int) async throws -> Data? {
        guard let frame = try await stream.receiveFrame(maximumPayloadBytes: frameLimit(limit, traced: operation != nil)) else {
            return nil
        }
        guard let operation else { return frame }
        let decoded = try decodeTraced(frame)
        guard decoded.operation == operation else { throw ClusterEnrolledLinkError.invalidHandshake }
        return decoded.payload
    }

    static func frameLimit(_ limit: Int, traced: Bool) -> Int {
        limit + (traced ? operationBytes : 0)
    }
}
