import Foundation

public struct ContainerizationHelperLogsRequest: Codable, Equatable, Sendable {
    public let resourceIdentifier: String
    public let lineLimit: Int
    public let cursor: UInt64?
    public let startAtEnd: Bool
    public let maximumBytes: Int?

    public init(
        resourceIdentifier: String,
        lineLimit: Int,
        cursor: UInt64? = nil,
        startAtEnd: Bool = false,
        maximumBytes: Int? = nil
    ) {
        self.resourceIdentifier = resourceIdentifier
        self.lineLimit = lineLimit
        self.cursor = cursor
        self.startAtEnd = startAtEnd
        self.maximumBytes = maximumBytes
    }

    private enum CodingKeys: String, CodingKey {
        case resourceIdentifier
        case lineLimit
        case cursor
        case startAtEnd
        case maximumBytes
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        resourceIdentifier = try values.decode(String.self, forKey: .resourceIdentifier)
        lineLimit = try values.decode(Int.self, forKey: .lineLimit)
        cursor = try values.decodeIfPresent(UInt64.self, forKey: .cursor)
        startAtEnd = try values.decodeIfPresent(Bool.self, forKey: .startAtEnd) ?? false
        maximumBytes = try values.decodeIfPresent(Int.self, forKey: .maximumBytes)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(resourceIdentifier, forKey: .resourceIdentifier)
        try values.encode(lineLimit, forKey: .lineLimit)
        try values.encodeIfPresent(cursor, forKey: .cursor)
        if startAtEnd {
            try values.encode(true, forKey: .startAtEnd)
        }
        try values.encodeIfPresent(maximumBytes, forKey: .maximumBytes)
    }
}

public struct ContainerizationHelperLogs: Codable, Equatable, Sendable {
    public let resourceIdentifier: String
    public let text: String
    public let lineLimit: Int
    public let cursorStart: UInt64?
    public let cursorEnd: UInt64?
    public let atCurrentEnd: Bool?

    public init(
        resourceIdentifier: String,
        text: String,
        lineLimit: Int,
        cursorStart: UInt64? = nil,
        cursorEnd: UInt64? = nil,
        atCurrentEnd: Bool? = nil
    ) {
        self.resourceIdentifier = resourceIdentifier
        self.text = RuntimeRedactionPolicy.default.redact(text)
        self.lineLimit = lineLimit
        self.cursorStart = cursorStart
        self.cursorEnd = cursorEnd
        self.atCurrentEnd = atCurrentEnd
    }
}

public struct ContainerizationHelperLogChunk: Equatable, Sendable {
    public let resourceIdentifier: String
    public let text: String
    public let cursorStart: UInt64
    public let cursorEnd: UInt64
    public let atCurrentEnd: Bool

    public init(
        resourceIdentifier: String,
        text: String,
        cursorStart: UInt64,
        cursorEnd: UInt64,
        atCurrentEnd: Bool
    ) {
        self.resourceIdentifier = resourceIdentifier
        self.text = RuntimeRedactionPolicy.default.redact(text)
        self.cursorStart = cursorStart
        self.cursorEnd = cursorEnd
        self.atCurrentEnd = atCurrentEnd
    }
}
