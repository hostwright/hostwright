import Foundation
import HostwrightState

package enum ClusterRestoreInventoryWire {
    static let maximumRequestBytes = 1_024
    package static let maximumReplyBytes = ClusterRestoreInventoryPage.maximumEncodedBytes

    package struct Request: Codable {
        package let nonce: UUID
        package let release: String
        package let scope: ClusterRestoreInventoryRequest

        package init(nonce: UUID, release: String, scope: ClusterRestoreInventoryRequest) {
            self.nonce = nonce
            self.release = release
            self.scope = scope
        }

        package static func decode(_ bytes: Data) throws -> Self {
            try ClusterCanonicalWireJSON.decode(Self.self, from: bytes, limit: maximumRequestBytes, invalid: ClusterRestoreInventoryError.invalidPage)
        }
    }

    package struct Reply: Codable {
        package let nonce: UUID
        package let release: String
        package let page: ClusterRestoreInventoryPage

        package init(nonce: UUID, release: String, page: ClusterRestoreInventoryPage) {
            self.nonce = nonce
            self.release = release
            self.page = page
        }

        package static func decode(_ bytes: Data) throws -> Self {
            try ClusterCanonicalWireJSON.decode(Self.self, from: bytes, limit: maximumReplyBytes, invalid: ClusterRestoreInventoryError.invalidPage)
        }
    }
}
