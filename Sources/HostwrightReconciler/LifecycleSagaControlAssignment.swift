import Foundation
import HostwrightRuntime
import HostwrightState

package struct ClusterControlDownWave: Sendable {
    package let wave: ClusterAssignedDownWave
    package let schedule: ClusterDownReplicaSchedule
    package let previousOperation: UUID
    package let manifestPath: String
    package let operatorGeneration: Int?

    package init(wave: ClusterAssignedDownWave, schedule: ClusterDownReplicaSchedule, previousOperation: UUID,
                 manifestPath: String, operatorGeneration: Int?) {
        self.wave = wave
        self.schedule = schedule
        self.previousOperation = previousOperation
        self.manifestPath = manifestPath
        self.operatorGeneration = operatorGeneration
    }

    package func requireAssignment(
        journal: ClusterInitialUpJournal, binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterAcceptedAssignment {
        try journal.requireControlTeardownAssignment(binding: binding, operation: operation, predecessor: wave.predecessor,
            previousOperation: previousOperation, wave: wave.index, schedule: schedule, manifestPath: manifestPath,
            authority: authority, operatorGeneration: operatorGeneration)
    }
}

extension LifecycleSagaExecutor {
    package func executeControlAssignment(
        plan: LifecyclePlan, binding: ClusterAssignmentBinding, authority: ClusterWorkerRemovalAuthority,
        groupID: String, lockOwner: String, down: ClusterControlDownWave?, controlEvidence: ClusterControlDependencyEvidence? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        guard let scope = plan.clusterScope, scope.nodeUUID == authority.controlNodeUUID else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let journal = ClusterInitialUpJournal(store: store)
        let requireAssignment: @Sendable () throws -> ClusterAcceptedAssignment = {
            try authorize()
            if let down {
                guard scope.down?.previousOperationUUID == down.previousOperation else { throw ClusterAssignmentStateError.invalidBinding }
                return try down.requireAssignment(journal: journal, binding: binding, operation: scope.operationUUID, authority: authority)
            }
            return try journal.requireControlAssignment(binding: binding, operation: scope.operationUUID, authority: authority)
        }
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation(lockWaitMilliseconds: 30_000) {
            let assignment = try requireAssignment()
            let validate: @Sendable () throws -> Void = {
                try controlEvidence?.requireCurrent()
                guard try requireAssignment() == assignment else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
            }
            let control = try ClusterAssignedLifecycleAuthority(
                controlAssignment: assignment, store: store, plan: plan, downWave: down.map { ($0.schedule, $0.wave) },
                controlEvidence: controlEvidence, validateCurrent: validate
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
