import CryptoKit
import Foundation

/// Owned by one trail under its lock. Only append preflight reuses successful
/// checks. External verification, recovery and export always verify from scratch.
final class AuditSegmentSignatures {
  private struct Verified: Equatable {
    let publicKey: Data
    let digest: Data
    let signature: Data
  }

  private var verified: [Verified] = []
  private let limit: Int

  init(limit: Int = 0) { self.limit = limit }

  func accepts(
    index: Int, key: P256.Signing.PublicKey, digest: Data, signature: Data
  ) -> Bool {
    guard (0..<limit).contains(index) else {
      return Self.verify(key: key, digest: digest, signature: signature)
    }
    let inputs = Verified(publicKey: key.x963Representation, digest: digest, signature: signature)
    if index < verified.count, verified[index] == inputs { return true }
    guard Self.verify(key: key, digest: digest, signature: signature) else { return false }
    if index < verified.count {
      verified[index] = inputs
    } else if index == verified.count {
      verified.append(inputs)
    }
    return true
  }

  private static func verify(key: P256.Signing.PublicKey, digest: Data, signature: Data) -> Bool {
    guard let parsed = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { return false }
    return key.isValidSignature(parsed, for: digest)
  }
}
