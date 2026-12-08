import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

enum DaemonClusterReplicaExec {
    static func commandRunner(environment: CLIEnvironment) -> ClusterAssignedReadinessCollection.ReplicaCommandRunner? {
        #if HOSTWRIGHT_TEST_RUNTIME
        if environment.clusterWorkerResetRuntimeMode.allowsRecordingInventory,
           let runtime = try? environment.runtimeAdapterForProvider(.appleContainerCLI) as? HostwrightTestRecordingRuntime {
            return { try await runtime.recordReplicaExec(service: $0, instance: $1, arguments: $2) }
        }
        #endif
        return nil
    }

    static func workerExecute(
        _ query: ClusterWorkerReplicaExecQuery, authority: ClusterWorkerAssignmentAuthority,
        collector: ClusterAssignedReadinessCollection, store: SQLiteStateStore,
        audit: any ControlSecurityAuditRecording, commandRunner: ClusterAssignedReadinessCollection.ReplicaCommandRunner? = nil,
        authorize: () throws -> Void
    ) async throws -> RuntimeReplicaExecResult {
        guard let replica = query.target.targets.first else { throw ClusterEnrolledLinkError.invalidHandshake }
        let entry = try DaemonClusterReplicaAudit(query)
        let subject = authority.controlNodeUUID.uuidString.lowercased()
        let request = "cluster-exec:\(query.target.requestUUID.uuidString.lowercased())"
        let operation = query.target.operationUUID.uuidString.lowercased()
        let repository = ClusterReplicaExecReceiptRepository(store: store)
        let timestamp = ISO8601DateFormatter()
        try authorize()
        guard try repository.claim(request: request, operation: operation, plan: query.target.binding.nodePlanSHA256, requestDigest: entry.digest,
                                   timestamp: timestamp.string(from: Date())) else { throw ControlRequestRepositoryError.idempotencyConflict }
        do {
            try entry.record(.accepted, subject: subject, using: audit)
            try authorize()
            let result = try await collector.executeReplicaCommand(replica, binding: query.target.binding,
                operationUUID: query.target.operationUUID, arguments: query.arguments, authority: authority,
                commandRunner: commandRunner, authorize: authorize)
            try authorize()
            try result.validate()
            let succeeded = result.exitCode == 0
            try entry.record(succeeded ? .succeeded : .failed, subject: subject, using: audit)
            try authorize()
            try repository.finish(request: request, succeeded: succeeded, timestamp: timestamp.string(from: Date()))
            return result
        } catch {
            try? repository.finish(request: request, succeeded: false, timestamp: timestamp.string(from: Date()))
            try entry.record(.failed, subject: subject, using: audit)
            throw error
        }
    }
}
