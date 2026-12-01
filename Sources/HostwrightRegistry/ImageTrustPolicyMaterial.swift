import Foundation

public struct ImageTrustPolicyMaterial: Equatable, Sendable {
    public let policySHA256: String
    public let trustedRootSHA256: String?
    public let authorityMaterialSHA256: [String: String]

    public static func resolve(
        _ policy: ImageTrustVerificationPolicy
    ) throws -> ImageTrustPolicyMaterial {
        let rootData = try policy.trustedRootPath.map {
            try imageTrustSecureFileData(
                path: $0,
                maximumBytes: 8 * 1_024 * 1_024
            )
        }
        var authorityDigests: [String: String] = [:]
        for authority in policy.authorities where authority.kind == .keyed {
            authorityDigests[authority.id] = imageTrustHexDigest(
                try imageTrustSecureFileData(
                    path: authority.publicKeyPath!,
                    maximumBytes: 1 * 1_024 * 1_024
                )
            )
        }
        let rootDigest = rootData.map(imageTrustHexDigest)
        return try binding(policy: policy, trustedRootSHA256: rootDigest, authorityMaterialSHA256: authorityDigests)
    }

    package static func binding(
        policy: ImageTrustVerificationPolicy,
        trustedRootSHA256 rootDigest: String?,
        authorityMaterialSHA256 authorityDigests: [String: String]
    ) throws -> ImageTrustPolicyMaterial {
        let keyedIDs = Set(policy.authorities.filter { $0.kind == .keyed }.map(\.id))
        let suppliedDigests = Array(authorityDigests.values) + (rootDigest.map { [$0] } ?? [])
        guard Set(authorityDigests.keys) == keyedIDs,
              (policy.trustedRootPath == nil) == (rootDigest == nil),
              suppliedDigests.allSatisfy({ $0.utf8.count == 64 && $0.wholeMatch(of: /[a-f0-9]{64}/) != nil }) else {
            throw ImageTrustVerifierError.invalidPolicy
        }
        let authorities = policy.authorities.map { authority -> [String: Any] in
            var value: [String: Any] = [
                "id": authority.id,
                "kind": authority.kind.rawValue
            ]
            if let path = authority.publicKeyPath {
                value["publicKeyPath"] = path
                value["publicKeySHA256"] = authorityDigests[authority.id]!
            }
            if let issuer = authority.issuer {
                value["issuer"] = issuer
            }
            if let identity = authority.identity {
                value["identity"] = identity
            }
            if let notBefore = authority.notBefore {
                value["notBeforeMilliseconds"] =
                    Int64((notBefore.timeIntervalSince1970 * 1_000).rounded())
            }
            if let notAfter = authority.notAfter {
                value["notAfterMilliseconds"] =
                    Int64((notAfter.timeIntervalSince1970 * 1_000).rounded())
            }
            if let revokedAt = authority.revokedAt {
                value["revokedAtMilliseconds"] =
                    Int64((revokedAt.timeIntervalSince1970 * 1_000).rounded())
            }
            return value
        }
        var canonical: [String: Any] = [
            "version": policy.version,
            "threshold": policy.threshold,
            "authorities": authorities
        ]
        if let path = policy.trustedRootPath,
           let rootDigest {
            canonical["trustedRootPath"] = path
            canonical["trustedRootSHA256"] = rootDigest
        }
        guard JSONSerialization.isValidJSONObject(canonical),
              let data = try? JSONSerialization.data(
                  withJSONObject: canonical,
                  options: [.sortedKeys, .withoutEscapingSlashes]
              ) else {
            throw ImageTrustVerifierError.invalidPolicy
        }
        return ImageTrustPolicyMaterial(
            policySHA256: imageTrustHexDigest(data),
            trustedRootSHA256: rootDigest,
            authorityMaterialSHA256: authorityDigests
        )
    }
}
