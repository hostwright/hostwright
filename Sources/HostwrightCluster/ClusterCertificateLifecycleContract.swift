import Foundation

public enum ClusterCertificateLifecycleContract {
    public static let metadataSchemaVersion = 1
    public static let journalSchemaVersion = 1
    public static let maximumPersistentReferenceBytes = 4_096
    public static let maximumStateBytes = 2 * 1_024 * 1_024
    public static let maximumAuthorityValidity: TimeInterval = 10 * 365 * 24 * 60 * 60
    public static let maximumLeafValidity: TimeInterval = 397 * 24 * 60 * 60
    public static let defaultAuthorityValidity: TimeInterval = 5 * 365 * 24 * 60 * 60
    public static let defaultLeafValidity: TimeInterval = 90 * 24 * 60 * 60
    public static let keyApplicationTagPrefix = "dev.hostwright.cluster.certificate.v1"
}

public struct ClusterCertificateOwnedReferences: Codable, Equatable, Sendable {
    public let keyPersistentReference: Data
    public let certificatePersistentReference: Data

    public init(
        keyPersistentReference: Data,
        certificatePersistentReference: Data
    ) throws {
        guard !keyPersistentReference.isEmpty,
              !certificatePersistentReference.isEmpty,
              keyPersistentReference.count
                <= ClusterCertificateLifecycleContract.maximumPersistentReferenceBytes,
              certificatePersistentReference.count
                <= ClusterCertificateLifecycleContract.maximumPersistentReferenceBytes,
              keyPersistentReference != certificatePersistentReference else {
            throw ClusterCertificateLifecycleError.invalidState(
                "persistent references are malformed"
            )
        }
        self.keyPersistentReference = keyPersistentReference
        self.certificatePersistentReference = certificatePersistentReference
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            keyPersistentReference: container.decode(
                Data.self,
                forKey: .keyPersistentReference
            ),
            certificatePersistentReference: container.decode(
                Data.self,
                forKey: .certificatePersistentReference
            )
        )
    }
}
