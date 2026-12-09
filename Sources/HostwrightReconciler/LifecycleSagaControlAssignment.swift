import Foundation
import HostwrightRuntime
import HostwrightState

package struct ClusterControlDownWave: Sendable {
    package let wave: ClusterAssignedDownWave
    package let schedule: ClusterDownReplicaSchedule
    package let previousOperation: UUID
    package let manifestPath: String
    package let operatorGeneration: Int?
    package let kind: ClusterInitialUpJournal.TeardownKind

    package init(wave: ClusterAssignedDownWave, schedule: ClusterDownReplicaSchedule, previousOperation: UUID,
                 manifestPath: String, operatorGeneration: Int?, kind: ClusterInitialUpJournal.TeardownKind = .down) {
        self.wave = wave
        self.schedule = schedule
        self.previousOperation = previousOperation
        self.manifestPath = manifestPath
        self.operatorGeneration = operatorGeneration
        self.kind = kind
    }

    package func requireAssignment(
        journal: ClusterInitialUpJournal, binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterAcceptedAssignment {
        try journal.requireControlTeardownAssignment(binding: binding, operation: operation, predecessor: wave.predecessor,
            previousOperation: previousOperation, wave: wave.index, schedule: schedule, manifestPath: manifestPath,
            authority: authority, operatorGeneration: operatorGeneration, kind: kind)
    }
}

package struct ClusterControlRemoval: Sendable {
    package let plan: ClusterInitialUpJournal.RemovalPlan
    package let schedule: ClusterDownReplicaSchedule

    package init(plan: ClusterInitialUpJournal.RemovalPlan, schedule: ClusterDownReplicaSchedule) {
        self.plan = plan
        self.schedule = schedule
    }

    package func requireAssignment(
        journal: ClusterInitialUpJournal, binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterAcceptedAssignment {
        guard operation == plan.operationUUID else { throw ClusterAssignmentStateError.invalidBinding }
        return try journal.requireControlRemoval(plan, binding: binding, schedule: schedule, authority: authority)
    }
}

package struct ClusterControlStart: Sendable {
    package let plan: ClusterInitialUpJournal.RetainedStartPlan
    package let schedule: ClusterDownReplicaSchedule

    package init(plan: ClusterInitialUpJournal.RetainedStartPlan, schedule: ClusterDownReplicaSchedule) {
        self.plan = plan
        self.schedule = schedule
    }

    package func requireAssignment(
        journal: ClusterInitialUpJournal, binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterAcceptedAssignment {
        guard operation == plan.operationUUID else { throw ClusterAssignmentStateError.invalidBinding }
        return try journal.requireControlStart(plan, binding: binding, schedule: schedule, authority: authority)
    }

    package func scope(
        journal: ClusterInitialUpJournal, authority: ClusterWorkerRemovalAuthority
    ) throws -> ClusterLifecyclePlanScope.Start {
        guard let stopped = try journal.loadTeardown(project: plan.projectUUID, schedule: schedule, authority: authority, kind: plan.teardownKind),
              stopped.entry.operationUUID == plan.teardownOperationUUID,
              let prior = stopped.entry.assignments[authority.controlNodeUUID],
              let next = plan.nodes.first(where: { $0.nodeUUID == authority.controlNodeUUID }) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return .init(assignmentUUID: next.binding.assignmentUUID, previousAssignmentUUID: prior.assignmentUUID,
                     previousOperationUUID: stopped.entry.operationUUID, previousKind: stopped.kind)
    }
}

extension LifecycleSagaExecutor {
    package func executeControlAssignment(
        plan: LifecyclePlan, binding: ClusterAssignmentBinding, authority: ClusterWorkerRemovalAuthority,
        groupID: String, lockOwner: String, down: ClusterControlDownWave?, controlEvidence: ClusterControlDependencyEvidence? = nil,
        removal: ClusterControlRemoval? = nil, start: ClusterControlStart? = nil, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        guard let scope = plan.clusterScope, scope.nodeUUID == authority.controlNodeUUID,
              removal == nil || (down == nil && start == nil && plan.command == .remove),
              start == nil || (down == nil && plan.command == .start) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let journal = ClusterInitialUpJournal(store: store)
        guard try scope.start == start?.scope(journal: journal, authority: authority) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let requireAssignment: @Sendable () throws -> ClusterAcceptedAssignment = {
            try authorize()
            if let start {
                return try start.requireAssignment(journal: journal, binding: binding, operation: scope.operationUUID, authority: authority)
            }
            if let removal {
                return try removal.requireAssignment(journal: journal, binding: binding, operation: scope.operationUUID, authority: authority)
            }
            if let down {
                guard plan.command.rawValue == down.kind.rawValue, scope.down?.previousOperationUUID == down.previousOperation else { throw ClusterAssignmentStateError.invalidBinding }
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
                controlEvidence: controlEvidence, wholeSliceCommand: start != nil ? .start : (removal != nil ? .remove : .up),
                validateCurrent: validate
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

    package func executeControlScaleDown(
        plan: LifecyclePlan, assignment: ClusterAcceptedAssignment, predecessor: ClusterAcceptedAssignment,
        groupID: String, authorize: @escaping @Sendable () throws -> Void
    ) async throws -> LifecycleSagaExecutionResult {
        let control = try ClusterAssignedLifecycleAuthority(controlScaleDown: assignment, predecessor: predecessor,
            store: store, plan: plan, validateCurrent: authorize)
        let inherited = RuntimeActivationAuthority.validator
        return try await RuntimeActivationAuthority.$validator.withValue({
            try inherited?()
            try authorize()
        }) {
            try authorize()
            return try await Self(copying: self, assignedAuthority: control).execute(
                plan: plan, operationID: assignment.clusterOperationUUID.uuidString.lowercased(), groupID: groupID,
                fencingToken: assignment.binding.fencingToken.uuidString.lowercased(), lockOwner: UUID().uuidString.lowercased()
            )
        }
    }
}
