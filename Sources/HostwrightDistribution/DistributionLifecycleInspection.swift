import Foundation

public enum DistributionLifecycleReadiness: String, Codable, Equatable, Sendable {
    case notInstalled = "not-installed"
    case ready
    case recoveryRequired = "recovery-required"
}

public struct DistributionLifecycleInspection: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let kind: String
    public let readiness: DistributionLifecycleReadiness
    public let status: DistributionInstallationStatus?
    public let pendingOperation: DistributionLifecycleJournal?
    public let payloadVerified: Bool?

    public init(
        readiness: DistributionLifecycleReadiness,
        status: DistributionInstallationStatus?,
        pendingOperation: DistributionLifecycleJournal?,
        payloadVerified: Bool? = nil
    ) {
        self.schemaVersion = 1
        self.kind = "distributionLifecycleInspection"
        self.readiness = readiness
        self.status = status
        self.pendingOperation = pendingOperation
        self.payloadVerified = payloadVerified
    }
}

struct DistributionRollbackRecord: Codable, Equatable {
    let schemaVersion: Int
    let kind: String
    let operationID: String
    let priorGeneration: Int
    let priorManifest: DistributionInstallManifest
    let installedManifest: DistributionInstallManifest
    let backupRelativePath: String
    let stateSnapshot: DistributionStateSnapshotRecord?
    let serviceBefore: DistributionManagedServiceState
    let priorPackageOrigin: DistributionPackageOrigin?
    let createdAt: String

    init(
        operationID: String,
        priorGeneration: Int,
        priorManifest: DistributionInstallManifest,
        installedManifest: DistributionInstallManifest,
        backupRelativePath: String,
        stateSnapshot: DistributionStateSnapshotRecord?,
        serviceBefore: DistributionManagedServiceState,
        priorPackageOrigin: DistributionPackageOrigin? = nil,
        createdAt: String
    ) {
        self.schemaVersion = 1
        self.kind = "distributionRollbackRecord"
        self.operationID = operationID
        self.priorGeneration = priorGeneration
        self.priorManifest = priorManifest
        self.installedManifest = installedManifest
        self.backupRelativePath = backupRelativePath
        self.stateSnapshot = stateSnapshot
        self.serviceBefore = serviceBefore
        self.priorPackageOrigin = priorPackageOrigin
        self.createdAt = createdAt
    }

    func validate() throws {
        let transaction = "\(DistributionLayout.lifecycleDirectoryName)/\(DistributionLayout.lifecycleTransactionsDirectoryName)/\(operationID)"
        guard schemaVersion == 1,
              kind == "distributionRollbackRecord",
              DistributionLifecycleJournal.isCanonicalUUID(operationID),
              priorGeneration > 0,
              backupRelativePath == transaction + "/backup",
              ISO8601DateFormatter().date(from: createdAt) != nil,
              try DistributionVersionTransition.classify(
                installedVersion: priorManifest.packageVersion,
                installedCommit: priorManifest.sourceCommit,
                candidateVersion: installedManifest.packageVersion,
                candidateCommit: installedManifest.sourceCommit
              ) == .upgrade else {
            throw DistributionError.lifecycleFailed("rollback record is invalid")
        }
        try priorManifest.validate()
        try installedManifest.validate()
        try stateSnapshot?.validate(transactionRelativePath: transaction)
        try priorPackageOrigin?.validate()
        if let priorPackageOrigin {
            guard try DistributionPackageVersion.make(from: priorManifest.packageVersion)
                == priorPackageOrigin.packageVersion else {
                throw DistributionError.lifecycleFailed(
                    "rollback package origin is not bound to the prior manifest"
                )
            }
        }
    }
}
