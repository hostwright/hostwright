import Foundation
import HostwrightRuntime
import HostwrightState

extension LifecycleSagaExecutor {
    package func executeControlUp(
        plan: LifecyclePlan, binding: ClusterAssignmentBinding, authority: ClusterWorkerRemovalAuthority,
        groupID: String, lockOwner: String, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        guard let scope = plan.clusterScope, scope.nodeUUID == authority.controlNodeUUID else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let journal = ClusterInitialUpJournal(store: store)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            try authorize()
            let assignment = try journal.requireControlAssignment(binding: binding, operation: scope.operationUUID, authority: authority)
            let validate: @Sendable () throws -> Void = {
                try authorize()
                guard try journal.requireControlAssignment(binding: binding, operation: scope.operationUUID, authority: authority) == assignment else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            let control = try ClusterAssignedLifecycleAuthority(
                controlAssignment: assignment, store: store, plan: plan, validateCurrent: validate
            )
            let inherited = RuntimeActivationAuthority.validator
            return try await RuntimeActivationAuthority.$validator.withValue({
                try inherited?()
                try validate()
            }) {
                try await Self(copying: self, assignedAuthority: control).execute(
                    plan: plan, operationID: scope.operationUUID.uuidString.lowercased(), groupID: groupID,
                    fencingToken: scope.fencingToken.uuidString.lowercased(), lockOwner: lockOwner
                )
            }
        }
    }
}
