import HostwrightRuntime

package struct ClusterReplicaLogTail: Codable, Equatable, Sendable {
    package static let maximumLines = 1_000
    package static let maximumTextBytes = 32 * 1_024

    package let lineLimit: Int
    package let truncated: Bool
    package let text: String

    package init(lineLimit: Int, raw: String) throws {
        guard (1...Self.maximumLines).contains(lineLimit) else { throw ClusterAssignmentStateError.invalidBinding }
        let redacted = RuntimeRedactionPolicy.default.redact(raw)
        let lines = redacted.split(separator: "\n", omittingEmptySubsequences: false)
        let trailingNewline = redacted.utf8.last == 10 ? 1 : 0
        let tail = lines.suffix(lineLimit + trailingNewline).joined(separator: "\n")
        let bytes = tail.utf8.suffix(Self.maximumTextBytes)
        let aligned = bytes.drop(while: { $0 & 0b1100_0000 == 0b1000_0000 })
        self.lineLimit = lineLimit
        text = String(decoding: aligned, as: UTF8.self)
        truncated = text != redacted
    }

    package func requireValid(requestedLines: Int) throws {
        let newlineCount = text.utf8.reduce(into: 0) { if $1 == 10 { $0 += 1 } }
        let lastLine = text.isEmpty || text.utf8.last == 10 ? 0 : 1
        guard lineLimit > 0, lineLimit <= requestedLines, lineLimit <= Self.maximumLines,
              text.utf8.count <= Self.maximumTextBytes, newlineCount + lastLine <= lineLimit,
              RuntimeRedactionPolicy.default.redact(text) == text else {
            throw ClusterAssignmentStateError.invalidBinding
        }
    }
}

package enum ClusterReplicaLogRead: Codable, Equatable, Sendable {
    case tail(ClusterReplicaLogTail)
    case exactRedactionUnavailable
}
