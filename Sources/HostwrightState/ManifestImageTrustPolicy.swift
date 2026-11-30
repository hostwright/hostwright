import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightRegistry

package enum ManifestImageTrustPolicy {
    package static func make(from source: HostwrightImageTrustPolicy) throws -> ImageTrustVerificationPolicy {
        let authorities = try source.authorities.map { authority in
            try ImageTrustAuthority(
                id: authority.id,
                kind: authority.type == .keyed ? .keyed : .keyless,
                publicKeyPath: authority.publicKey,
                issuer: authority.issuer,
                identity: authority.identity,
                notBefore: try authority.notBefore.map(parseTimestamp),
                notAfter: try authority.notAfter.map(parseTimestamp),
                revokedAt: try authority.revokedAt.map(parseTimestamp)
            )
        }
        return try ImageTrustVerificationPolicy(
            version: source.version,
            threshold: source.threshold,
            trustedRootPath: source.trustedRoot,
            authorities: authorities
        )
    }

    private static func parseTimestamp(_ value: String) throws -> Date {
        let base = ISO8601DateFormatter()
        base.formatOptions = [.withInternetDateTime]
        if let date = base.date(from: value) {
            return date
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [
            .withInternetDateTime, .withFractionalSeconds
        ]
        guard let date = fractional.date(from: value) else {
            throw HostwrightDiagnostic(
                code: .manifestValidationFailed,
                message: "imageTrust contains an invalid RFC3339 timestamp."
            )
        }
        return date
    }
}
