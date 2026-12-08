import Foundation

public struct HostwrightSecretValue: Sendable {
    public static let maximumByteCount = 64 * 1_024

    let data: Data

    public init(_ value: String) throws {
        try self.init(utf8Data: Data(value.utf8))
    }

    public init(utf8Data: Data) throws {
        guard utf8Data.count <= Self.maximumByteCount else {
            throw SecretStoreError.invalidValue(
                "Secret values must not exceed 64 KiB."
            )
        }
        guard String(data: utf8Data, encoding: .utf8) != nil else {
            throw SecretStoreError.invalidValue(
                "Secret values must contain valid UTF-8."
            )
        }
        guard !utf8Data.contains(0) else {
            throw SecretStoreError.invalidValue(
                "Secret values must not contain null bytes."
            )
        }
        self.data = utf8Data
    }

    public var byteCount: Int {
        data.count
    }

    package var utf8Data: Data { data }

    public func dataString() -> String {
        String(decoding: data, as: UTF8.self)
    }
}
