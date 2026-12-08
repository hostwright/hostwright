import Foundation
import HostwrightControlPlane

enum ClusterCanonicalWireJSON {
    static func decode<Value: Codable>(
        _ type: Value.Type, from bytes: Data, limit: Int, invalid: any Error = ClusterEnrolledLinkError.invalidHandshake
    ) throws -> Value {
        guard (1...limit).contains(bytes.count) else { throw invalid }
        let value = try JSONDecoder().decode(type, from: bytes)
        guard try ControlPlaneCanonicalJSON.encode(value) == bytes else { throw invalid }
        return value
    }
}
