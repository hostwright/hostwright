import Foundation

public enum ClusterLinkFrameError: Error, Equatable, Sendable {
    case invalidLimit, invalidLength, truncated, extraBytes
}

package enum ClusterLinkFrame {
    package static let maximumPayloadBytes = 8 * 1_024 * 1_024
    static let headerBytes = 4

    static func validate(limit: Int) throws {
        guard (1...maximumPayloadBytes).contains(limit) else { throw ClusterLinkFrameError.invalidLimit }
    }

    static func header(for count: Int, limit: Int) throws -> Data {
        try validate(limit: limit)
        guard (1...limit).contains(count) else { throw ClusterLinkFrameError.invalidLength }
        var networkLength = UInt32(count).bigEndian
        return withUnsafeBytes(of: &networkLength) { Data($0) }
    }

    static func payloadLength(header: Data, limit: Int) throws -> Int {
        try validate(limit: limit)
        guard header.count == headerBytes else { throw ClusterLinkFrameError.truncated }
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...limit).contains(count) else { throw ClusterLinkFrameError.invalidLength }
        return count
    }

    package static func decodeSingleFrame(_ bytes: Data, limit: Int = maximumPayloadBytes) throws -> Data {
        let length = try payloadLength(header: bytes.prefix(headerBytes), limit: limit)
        let payload = bytes.dropFirst(headerBytes)
        guard payload.count >= length else { throw ClusterLinkFrameError.truncated }
        guard payload.count == length else { throw ClusterLinkFrameError.extraBytes }
        return Data(payload)
    }
}
