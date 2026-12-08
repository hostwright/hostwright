import Foundation
import HostwrightControlPlane
import HostwrightState

extension ClusterWorkerLifecyclePlanning {
    package static func resumePersistedProjects(
        store: SQLiteStateStore, after cursor: UUID?, credential: ClusterWorkerMembershipRepository.Credential,
        requireOrdinaryMode: @escaping @Sendable () throws -> Void,
        auditRecorder: (any ControlSecurityAuditRecording)? = nil,
        planner: (String) throws -> ClusterWorkerLifecyclePlanning
    ) async throws -> UUID? {
        try requireOrdinaryMode()
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let projects = try journal.currentProjects(after: cursor)
        for project in projects {
            try Task.checkCancellation()
            try requireOrdinaryMode()
            do {
                guard let assignment = try journal.current(project: project) else { continue }
                let lifecycle = try planner(assignment.binding.nodePlanSHA256)
                if try await lifecycle.resumePersistedUp(
                    accepted: assignment, credential: credential, auditRecorder: auditRecorder, requireOrdinaryMode: requireOrdinaryMode
                ) != nil { return project }
                let restart = ClusterWorkerExitedRestart(store: store, environment: lifecycle.environment, auditRecorder: auditRecorder)
                if try await restart.reconcile(project: project, credential: credential, requireOrdinaryMode: requireOrdinaryMode) {
                    return project
                }
            } catch {
                try Task.checkCancellation()
                try requireOrdinaryMode()
            }
        }
        return projects.count == ClusterWorkerAssignmentJournal.maximumProjectPageSize ? projects.last : nil
    }
}
