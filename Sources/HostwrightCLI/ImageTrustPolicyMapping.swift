import HostwrightCore
import HostwrightManifest
import HostwrightRegistry
import HostwrightState

enum ImageTrustPolicyMapping {
    static func map(
        _ manifest: HostwrightManifest
    ) throws -> (
        policy: ImageTrustVerificationPolicy,
        material: ImageTrustPolicyMaterial
    ) {
        guard let source = manifest.imageTrust else {
            throw HostwrightDiagnostic(
                code: .manifestValidationFailed,
                message: "The manifest does not declare imageTrust. No trust evidence was changed."
            )
        }
        do {
            let policy = try ManifestImageTrustPolicy.make(from: source)
            return (
                policy,
                try ImageTrustPolicyMaterial.resolve(policy)
            )
        } catch let diagnostic as HostwrightDiagnostic {
            throw diagnostic
        } catch {
            throw HostwrightDiagnostic(
                code: .manifestValidationFailed,
                message: "The imageTrust policy or its trust material is invalid or unsafe."
            )
        }
    }

    static func selectService(
        _ requested: String?,
        manifest: HostwrightManifest
    ) throws -> String {
        if let requested {
            guard manifest.services.contains(where: {
                $0.name == requested
            }) else {
                throw HostwrightDiagnostic(
                    code: .commandUsage,
                    message: "Manifest does not declare service '\(requested)'. No trust evidence was changed."
                )
            }
            return requested
        }
        guard manifest.services.count == 1,
              let service = manifest.services.first else {
            throw HostwrightDiagnostic(
                code: .commandUsage,
                message: "Image trust verification requires --service when the manifest declares more than one service."
            )
        }
        return service.name
    }
}
