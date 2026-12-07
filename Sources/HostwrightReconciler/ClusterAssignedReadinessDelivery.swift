import Foundation
import HostwrightState

package struct ClusterAssignedReadinessDelivery: Sendable {
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func receive(
        _ facts: [ClusterDependencyFact], binding: ClusterAssignmentBinding,
        operationUUID: UUID, authority: ClusterWorkerAssignmentAuthority, now: Date = Date()
    ) throws {
        let journal = ClusterWorkerAssignmentJournal(store: store)
        guard let assignment = try journal.current(project: binding.projectUUID),
              assignment.binding == binding, assignment.clusterOperationUUID == operationUUID,
              let group = try store.operationGroups.latest(groupIdempotencyKey: binding.nodePlanSHA256),
              group.status == .active || group.status == .interrupted,
              group.planHash == binding.nodePlanSHA256,
              group.operationID == operationUUID.uuidString.lowercased(),
              group.fencingToken == binding.fencingToken.uuidString.lowercased() else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        let plan = try LifecyclePersistedIntentCodec.decode(group.intentJSONRedacted)
        let accepted = try ClusterAssignedLifecycleAuthority(assignment: assignment, session: authority, store: store, plan: plan)
        guard let scope = accepted.factScope else { throw ClusterDependencyFactError.unauthorizedSource }
        try accepted.facts.receiveFromControl(facts, scope: scope, now: now, authority: authority)
    }
}
