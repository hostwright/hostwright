import Foundation

extension StateIntegrityService {
    public func inspectNonMutating() throws -> StateIntegrityReport {
        try inspectNonMutating(includingWorkerMembership: false).report
    }

    package func inspectNonMutatingWithWorkerMembership() throws -> (report: StateIntegrityReport, isWorker: Bool) {
        try inspectNonMutating(includingWorkerMembership: true)
    }

    private func inspectNonMutating(includingWorkerMembership: Bool) throws -> (report: StateIntegrityReport, isWorker: Bool) {
        try store.configuration.validateExistingPath()
        return try StateAccessCoordinator(configuration: store.configuration)
            .withExistingSharedLockIfPresent {
                let expectedIdentity = try store.configuration.validateSQLiteFileSet()
                guard expectedIdentity != nil else {
                    throw StateStoreError.openFailed(
                        path: store.path,
                        message: "the selected state database does not exist"
                    )
                }
                let pathManager = SecureStatePathManager()
                try pathManager.validateCheckpointedSQLiteFileSetForNonMutatingRead(store.path)
                let connection = try SQLiteConnection(
                    path: store.path,
                    createIfNeeded: false,
                    readOnly: true,
                    profile: .nonMutatingInspection
                )
                defer { try? connection.close() }
                let openedIdentity = try store.configuration.validateSQLiteFileSet()
                guard expectedIdentity == openedIdentity else {
                    throw StateStoreError.pathPolicyViolation(
                        path: store.path,
                        message: "the state database identity changed while doctor was opening it"
                    )
                }
                let fingerprint = try StateMaintenanceFileSupport.fingerprint(connection.path)
                let report = try inspect(
                    connection: connection,
                    fingerprint: fingerprint
                )
                let isWorker: Bool
                if includingWorkerMembership,
                   report.health != .unrecoverable,
                   let schema = report.stateSchemaVersion, schema >= ClusterStateSchema.version,
                   report.checks.contains(where: { $0.identifier == "hostwright.application-identity" && $0.status == .passed }) {
                    isWorker = try !connection.query("""
                        SELECT 1 FROM cluster_membership
                        WHERE singleton = 1 AND credential_owner_uuid IS NOT NULL
                          AND server_certificate_sha256 <> client_certificate_sha256
                          AND leaf_expires_at_ms > 0 AND ca_der_base64 IS NOT NULL
                          AND NOT EXISTS (SELECT 1 FROM cluster_identity)
                          AND NOT EXISTS (SELECT 1 FROM cluster_worker_reset WHERE completed = 0)
                        """).isEmpty
                } else {
                    isWorker = false
                }
                try connection.close()
                try pathManager.validateCheckpointedSQLiteFileSetForNonMutatingRead(store.path)
                let finalIdentity = try store.configuration.validateSQLiteFileSet()
                let finalFingerprint = try StateMaintenanceFileSupport.fingerprint(store.path)
                guard expectedIdentity == finalIdentity, fingerprint == finalFingerprint else {
                    throw StateStoreError.databaseLocked(
                        path: store.path,
                        message: "state changed during immutable doctor inspection; retry after active state operations finish"
                    )
                }
                return (report, isWorker)
            }
    }
}
