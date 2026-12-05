import Foundation

public struct ContainerizationHelperPinnedImagePull: Codable, Equatable, Sendable {
    public let request: RuntimeImageLifecycleRequest
    public let planSHA256: String

    public init(request: RuntimeImageLifecycleRequest, planSHA256: String) {
        self.request = request
        self.planSHA256 = planSHA256
    }

    public func requireConfirmed(capabilitySHA256: String, idempotencyKey: String) throws -> (reference: String, digest: String) {
        guard request.schemaVersion == RuntimeImageLifecycleRequest.currentSchemaVersion,
              request.operation == .pull, request.sourceReferences.count == 1, let reference = request.sourceReferences.first,
              request.operationID == UUID(uuidString: request.operationID)?.uuidString.lowercased(),
              request.capabilitySHA256 == capabilitySHA256, request.idempotencyKey == idempotencyKey,
              idempotencyKey.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              request.expectedSourceDigests.isEmpty, request.targetReference == nil, request.contextPath == nil,
              request.dockerfilePath == nil, request.archivePath == nil, !request.offline, !request.noCache,
              (request.platformOS == nil && request.platformArchitecture == nil) ||
                (request.platformOS == "linux" && request.platformArchitecture == "arm64"),
              planSHA256 == (try request.planSHA256()) else {
            throw ContainerizationHelperServiceError.invalidPayload
        }
        _ = try RuntimeImageLifecycleContract.validatedReference(reference)
        let parts = reference.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].split(separator: "/").last?.contains(":") == false else {
            throw ContainerizationHelperServiceError.invalidPayload
        }
        return (reference, try RuntimeImageLifecycleContract.validatedDigest(String(parts[1])))
    }
}

public struct ContainerizationHelperPinnedImagePullResult: Codable, Equatable, Sendable {
    public let evidence: ContainerizationHelperImageEvidence
    public let inserted: Bool

    public init(evidence: ContainerizationHelperImageEvidence, inserted: Bool) {
        self.evidence = evidence
        self.inserted = inserted
    }
}

public struct ContainerizationHelperImageRequest: Codable, Equatable, Sendable {
    public let reference: String

    public init(reference: String) {
        self.reference = reference
    }
}

public struct ContainerizationHelperImageEvidence: Codable, Equatable, Sendable {
    public let reference: String
    public let descriptorDigest: String
    public let variantDigest: String
    public let architecture: String
    public let operatingSystem: String

    public init(
        reference: String,
        descriptorDigest: String,
        variantDigest: String,
        architecture: String,
        operatingSystem: String
    ) {
        self.reference = reference
        self.descriptorDigest = descriptorDigest
        self.variantDigest = variantDigest
        self.architecture = architecture
        self.operatingSystem = operatingSystem
    }

    public init(_ evidence: RuntimeLocalImageEvidence) {
        self.init(
            reference: evidence.reference,
            descriptorDigest: evidence.descriptorDigest,
            variantDigest: evidence.variantDigest,
            architecture: evidence.architecture,
            operatingSystem: evidence.operatingSystem
        )
    }

    public static func verifiedLocalImage(
        reference: String, storedDescriptorDigest: String, variantDigest: String, architecture: String, operatingSystem: String
    ) throws -> Self {
        let reference = try RuntimeImageLifecycleContract.validatedReference(reference)
        let stored = try RuntimeImageLifecycleContract.validatedDigest(storedDescriptorDigest)
        let variant = try RuntimeImageLifecycleContract.validatedDigest(variantDigest)
        let parts = reference.split(separator: "@", omittingEmptySubsequences: false)
        let descriptor: String
        if parts.count == 2 {
            let pinned = try RuntimeImageLifecycleContract.validatedDigest(String(parts[1]))
            // The SDK wraps a single image manifest in a local index.
            guard pinned == stored || pinned == variant else { throw RuntimeImageDigestLockError.evidenceMismatch }
            descriptor = pinned
        } else {
            descriptor = stored
        }
        return Self(reference: reference, descriptorDigest: descriptor, variantDigest: variant,
                    architecture: architecture, operatingSystem: operatingSystem)
    }
}

public extension RuntimeProviderFeature {
    static let pinnedImagePull = RuntimeProviderFeature(rawValue: "pinned-image-pull")
}
