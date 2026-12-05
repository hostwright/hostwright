import Foundation
import HostwrightCore
import HostwrightObservability
import HostwrightRuntime
import HostwrightState

public enum LifecyclePersistedIntentCodecError: Error, Equatable, Sendable {
    case encodingFailed
    case decodingFailed
}

public enum LifecyclePersistedIntentCodec {
    private struct Envelope: Codable {
        let schemaVersion: Int
        let planBase64: String
        let planSHA256: String
        let capabilitySHA256: String?
        let recoveryStateBase64: String?
    }

    private static let schemaVersion = 1

    public static func encode(
        _ plan: LifecyclePlan,
        recoveryStateJSONRedacted: String? = nil
    ) throws -> String {
        let planData = Data(try plan.canonicalJSON().utf8)
        let recoveryStateBase64: String?
        if let recoveryStateJSONRedacted {
            guard let data = recoveryStateJSONRedacted.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: data),
                  value is [String: Any],
                  let canonicalData = try? JSONSerialization.data(
                      withJSONObject: value,
                      options: [.sortedKeys]
                  ) else {
                throw LifecyclePersistedIntentCodecError.encodingFailed
            }
            recoveryStateBase64 = canonicalData.base64EncodedString()
        } else {
            recoveryStateBase64 = nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let value = try? encoder.encode(
            Envelope(
                schemaVersion: schemaVersion,
                planBase64: planData.base64EncodedString(),
                planSHA256: plan.planSHA256,
                capabilitySHA256: plan.capabilitySHA256,
                recoveryStateBase64: recoveryStateBase64
            )
        ), let encoded = String(data: value, encoding: .utf8) else {
            throw LifecyclePersistedIntentCodecError.encodingFailed
        }
        return encoded
    }

    public static func decode(_ value: String) throws -> LifecyclePlan {
        guard let data = value.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.schemaVersion == schemaVersion,
              let planData = Data(base64Encoded: envelope.planBase64),
              planData.base64EncodedString() == envelope.planBase64,
              let plan = try? JSONDecoder().decode(
                  LifecyclePlan.self,
                  from: planData
              ),
              plan.planSHA256 == envelope.planSHA256,
              envelope.capabilitySHA256 == nil ||
                envelope.capabilitySHA256 == plan.capabilitySHA256 else {
            throw LifecyclePersistedIntentCodecError.decodingFailed
        }
        return plan
    }

    public static func decodeRecoveryStateJSONRedacted(
        _ value: String
    ) throws -> String? {
        _ = try decode(value)
        guard let data = value.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              let recoveryStateBase64 = envelope.recoveryStateBase64 else {
            return nil
        }
        guard let recoveryData = Data(base64Encoded: recoveryStateBase64),
              recoveryData.base64EncodedString() == recoveryStateBase64,
              let object = try? JSONSerialization.jsonObject(with: recoveryData),
              object is [String: Any],
              let canonicalData = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.sortedKeys]
              ),
              let json = String(data: canonicalData, encoding: .utf8) else {
            throw LifecyclePersistedIntentCodecError.decodingFailed
        }
        return json
    }
}

public enum LifecycleMutationCheckpointClass: String, Codable, Equatable, Sendable {
    case intent
    case forwardEffect = "forward-effect"
    case verification
    case compensation
    case restoredHealth = "restored-health"
    case finalizer
    case interruption
    case safeHold = "safe-hold"
    case terminal
}

public enum LifecycleMutationRecoveryClass: String, Codable, Equatable, Sendable {
    case resume
    case reobserve
    case safeHold = "safe-hold"
    case complete
}

public struct LifecycleMutationCheckpointRecord: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let checkpoint: String
    public let classification: LifecycleMutationCheckpointClass
    public let recovery: LifecycleMutationRecoveryClass
    public let nodeKey: String?

    public init?(checkpoint: String) {
        guard !checkpoint.isEmpty, checkpoint.utf8.count <= 255 else {
            return nil
        }
        let exact: (
            LifecycleMutationCheckpointClass,
            LifecycleMutationRecoveryClass
        )?
        switch checkpoint {
        case "intent-persisted": exact = (.intent, .resume)
        case "verified": exact = (.terminal, .complete)
        case "compensated": exact = (.terminal, .complete)
        case "rollback-restored-health-verified":
            exact = (.restoredHealth, .complete)
        case "rollback-restored-health-safe-hold":
            exact = (.restoredHealth, .safeHold)
        case "finalizer:started", "finalizer:failed":
            exact = (.finalizer, .reobserve)
        case "finalizer:verified": exact = (.finalizer, .complete)
        default: exact = nil
        }
        if let exact {
            schemaVersion = Self.currentSchemaVersion
            self.checkpoint = checkpoint
            classification = exact.0
            recovery = exact.1
            nodeKey = nil
            return
        }

        guard let separator = checkpoint.lastIndex(of: ":") else {
            return nil
        }
        let node = String(checkpoint[..<separator])
        let suffix = String(checkpoint[checkpoint.index(after: separator)...])
        guard !node.isEmpty else { return nil }
        let classified: (
            LifecycleMutationCheckpointClass,
            LifecycleMutationRecoveryClass
        )?
        switch suffix {
        case "effect-pending": classified = (.forwardEffect, .reobserve)
        case "verified", "verified-after-resume":
            classified = (.verification, .complete)
        case "compensation-pending": classified = (.compensation, .reobserve)
        case "compensated": classified = (.compensation, .complete)
        case "compensation-ambiguous-after-resume",
             "compensation-attempts-exhausted",
             "compensation-context-stale",
             "compensation-failed",
             "compensation-record-mismatch",
             "compensation-unavailable", "compensation-safe-hold":
            classified = (.compensation, .safeHold)
        case "restored-health-safe-hold":
            classified = (.restoredHealth, .safeHold)
        case "cancelled-before-effect", "cancelled-no-effect", "remote-dependency-wait":
            classified = (.interruption, .resume)
        case "ambiguous-after-resume", "ambiguous-effect",
             "accepted-without-effect", "context-stale",
             "irreversible-effect-safe-hold", "cancelled-during-effect":
            classified = (.safeHold, .safeHold)
        default: classified = nil
        }
        guard let classified else { return nil }
        schemaVersion = Self.currentSchemaVersion
        self.checkpoint = checkpoint
        classification = classified.0
        recovery = classified.1
        nodeKey = node
    }
}

public protocol LifecycleSagaClock: Sendable {
    func now() -> String
}

public struct LifecycleSystemClock: LifecycleSagaClock {
    public init() {}

    public func now() -> String {
        ISO8601DateFormatter().string(from: Date())
    }
}

public enum LifecycleSagaExecutionStatus: String, Codable, Equatable, Sendable {
    case succeeded
    case alreadySucceeded = "already-succeeded"
    case compensated
    case interrupted
    case safeHold = "safe-hold"
}

public struct LifecycleSagaExecutionResult: Equatable, Sendable {
    public let status: LifecycleSagaExecutionStatus
    public let operationID: String
    public let groupID: String
    public let planSHA256: String
    public let checkpoint: String
    public let completedNodeKeys: [String]
    public let recoveryHintRedacted: String
    public let recoveryReasonCode: String?

    public init(
        status: LifecycleSagaExecutionStatus,
        operationID: String,
        groupID: String,
        planSHA256: String,
        checkpoint: String,
        completedNodeKeys: [String],
        recoveryHintRedacted: String,
        recoveryReasonCode: String? = nil
    ) {
        self.status = status
        self.operationID = operationID
        self.groupID = groupID
        self.planSHA256 = planSHA256
        self.checkpoint = checkpoint
        self.completedNodeKeys = completedNodeKeys
        self.recoveryHintRedacted = recoveryHintRedacted
        self.recoveryReasonCode = recoveryReasonCode
    }
}

public enum LifecycleSagaError: Error, Equatable, Sendable {
    case invalidIdentity(String)
    case operationConflict(existingGroupID: String)
    case persistedPlanMismatch
    case stateFailure(String)
}

private struct LifecycleSagaRecoveryResult: Sendable {
    let node: LifecyclePlanNode
    let attempt: Int
    let observation: LifecycleSagaObservation
}

private struct LifecycleSagaValidationResult: Sendable {
    let node: LifecyclePlanNode
    let attempt: Int
    let validation: LifecycleSagaValidation
}

private struct LifecycleSagaAttemptResult: Sendable {
    let node: LifecyclePlanNode
    let attempt: Int
    let outcome: LifecycleSagaApplyOutcome
    let observation: LifecycleSagaObservation
}

private enum LifecycleSagaWaveResult: Sendable {
    case advanced(Set<String>)
    case terminal(LifecycleSagaExecutionResult)
}

public struct LifecycleSagaExecutor: Sendable {
    public static let maximumAttempts = 3
    public static let leaseDurationSeconds = 900

    private let store: SQLiteStateStore
    private let effects: any LifecycleSagaEffects
    private let validator: any LifecycleSagaContextValidating
    private let clock: any LifecycleSagaClock
    private let recoveryStateJSONRedacted: String?
    private let finalizer: (any LifecycleSagaFinalizing)?
    private let assignedAuthority: ClusterAssignedLifecycleAuthority?

    public init(
        store: SQLiteStateStore,
        effects: any LifecycleSagaEffects,
        validator: any LifecycleSagaContextValidating,
        clock: any LifecycleSagaClock = LifecycleSystemClock(),
        recoveryStateJSONRedacted: String? = nil,
        finalizer: (any LifecycleSagaFinalizing)? = nil
    ) {
        self.store = store
        self.effects = effects
        self.validator = validator
        self.clock = clock
        self.recoveryStateJSONRedacted = recoveryStateJSONRedacted
        self.finalizer = finalizer
        self.assignedAuthority = nil
    }

    private init(copying executor: Self, assignedAuthority: ClusterAssignedLifecycleAuthority) {
        store = executor.store
        effects = executor.effects
        validator = executor.validator
        clock = executor.clock
        recoveryStateJSONRedacted = executor.recoveryStateJSONRedacted
        finalizer = executor.finalizer
        self.assignedAuthority = assignedAuthority
    }

    package func executeAssigned(
        plan: LifecyclePlan, binding: ClusterAssignmentBinding, authority: ClusterWorkerAssignmentAuthority,
        groupID: String, lockOwner: String
    ) async throws -> LifecycleSagaExecutionResult {
        guard let scope = plan.clusterScope else { throw ClusterAssignmentStateError.invalidBinding }
        return try await ClusterWorkerAssignmentJournal(store: store).withCurrent(
            binding, operationUUID: scope.operationUUID, authority: authority
        ) { assignment in
            let accepted = try ClusterAssignedLifecycleAuthority(
                assignment: assignment, session: authority, store: store, plan: plan
            )
            return try await Self(copying: self, assignedAuthority: accepted).execute(
                plan: plan, operationID: scope.operationUUID.uuidString.lowercased(), groupID: groupID,
                fencingToken: scope.fencingToken.uuidString.lowercased(), lockOwner: lockOwner
            )
        }
    }

    public func execute(
        plan: LifecyclePlan,
        operationID: String,
        groupID: String,
        fencingToken: String,
        lockOwner: String,
        lockExpiresAt: String? = nil,
        groupIdempotencyKey: String? = nil,
        allowFailedSafeHoldResume: Bool = false
    ) async throws -> LifecycleSagaExecutionResult {
        guard let session = HostwrightTraceContext.session else {
            return try await executeUntraced(
                plan: plan,
                operationID: operationID,
                groupID: groupID,
                fencingToken: fencingToken,
                lockOwner: lockOwner,
                lockExpiresAt: lockExpiresAt,
                groupIdempotencyKey: groupIdempotencyKey,
                allowFailedSafeHoldResume: allowFailedSafeHoldResume
            )
        }
        session.linkOperation(operationID)
        let token = session.start(
            .sagaExecute,
            attributes: [try? HostwrightTraceAttribute(key: .phase, value: "execute")]
                .compactMap { $0 }
        )
        do {
            let result = try await HostwrightTraceContext.withSpan(token) {
                try await executeUntraced(
                    plan: plan,
                    operationID: operationID,
                    groupID: groupID,
                    fencingToken: fencingToken,
                    lockOwner: lockOwner,
                    lockExpiresAt: lockExpiresAt,
                    groupIdempotencyKey: groupIdempotencyKey,
                    allowFailedSafeHoldResume: allowFailedSafeHoldResume
                )
            }
            let status: HostwrightTraceSpanStatus = [.succeeded, .alreadySucceeded].contains(result.status)
                ? .succeeded
                : (result.status == .interrupted ? .cancelled : .failed)
            _ = session.finish(token, status: status)
            return result
        } catch {
            _ = session.finish(token, status: error is CancellationError ? .cancelled : .failed)
            throw error
        }
    }

    private func executeUntraced(
        plan: LifecyclePlan,
        operationID: String,
        groupID: String,
        fencingToken: String,
        lockOwner: String,
        lockExpiresAt: String? = nil,
        groupIdempotencyKey: String? = nil,
        allowFailedSafeHoldResume: Bool = false
    ) async throws -> LifecycleSagaExecutionResult {
        let resolvedGroupIdempotencyKey = groupIdempotencyKey ?? plan.planSHA256
        guard (plan.clusterScope == nil) == (assignedAuthority == nil),
              HostwrightResourceUUID.isValid(operationID),
              HostwrightResourceUUID.isValid(groupID),
              HostwrightResourceUUID.isValid(fencingToken),
              resolvedGroupIdempotencyKey.range(
                  of: "^[a-f0-9]{64}$",
                  options: .regularExpression
              ) != nil,
              !lockOwner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LifecycleSagaError.invalidIdentity(
                "Lifecycle saga requires authorized plan scope, canonical operation, group, and fencing UUIDs, and a lock owner."
            )
        }
        let normalizedFence = fencingToken.lowercased()
        let group = try prepareGroup(
            plan: plan,
            operationID: operationID.lowercased(),
            groupID: groupID.lowercased(),
            fencingToken: normalizedFence,
            lockOwner: lockOwner,
            lockExpiresAt: lockExpiresAt,
            groupIdempotencyKey: resolvedGroupIdempotencyKey,
            allowFailedSafeHoldResume: allowFailedSafeHoldResume
        )
        guard let mutationCheckpoint = LifecycleMutationCheckpointRecord(
            checkpoint: group.checkpoint
        ) else {
            throw LifecycleSagaError.stateFailure(
                "Lifecycle checkpoint contract v1 does not recognize the exact persisted checkpoint. No external effect was attempted."
            )
        }
        if group.status == .succeeded {
            return result(
                status: .alreadySucceeded,
                plan: plan,
                operationID: operationID,
                groupID: group.id,
                checkpoint: group.checkpoint,
                completed: plan.nodes.map(\.key),
                hint: ""
            )
        }
        if group.status == .failed {
            let planNodeKeys = Set(plan.nodes.map(\.key))
            return result(
                status: .safeHold,
                plan: plan,
                operationID: operationID,
                groupID: group.id,
                checkpoint: group.checkpoint,
                completed: try completedNodeKeys(groupID: group.id).intersection(planNodeKeys),
                hint: group.manualRecoveryHintRedacted
            )
        }
        let mutationFence = try store.acquireOperationMutationFence(
            groupID: group.id
        )
        defer { mutationFence.release() }
        guard let currentLease = try store.operationGroups.load(id: group.id),
              currentLease.status == .active,
              currentLease.planHash == group.planHash,
              currentLease.fencingToken == group.fencingToken,
              currentLease.lockOwner == group.lockOwner,
              currentLease.lockExpiresAt == group.lockExpiresAt else {
            throw LifecycleSagaError.stateFailure(
                "Lifecycle execution lost its exact operation mutation fence before effects."
            )
        }
        guard group.planHash == plan.planSHA256,
              group.fencingToken == normalizedFence else {
            throw LifecycleSagaError.persistedPlanMismatch
        }

        let planNodeKeys = Set(plan.nodes.map(\.key))
        var completed = try completedNodeKeys(groupID: group.id).intersection(planNodeKeys)
        if mutationCheckpoint.classification == .compensation ||
            mutationCheckpoint.classification == .restoredHealth {
            let rollbackKeys = Set(
                try store.operationGroupSteps.load(groupID: group.id)
                    .filter { $0.direction == .rollback }
                    .map(\.stepKey)
            )
            let compensationNodes = plan.nodes.filter {
                rollbackKeys.contains($0.key)
            }
            return try await compensate(
                plan: plan,
                group: group,
                completed: completed,
                currentNodes: compensationNodes,
                reason: group.manualRecoveryHintRedacted.isEmpty
                    ? "Resuming the exact persisted compensation checkpoint."
                    : group.manualRecoveryHintRedacted
            )
        }
        while completed != planNodeKeys {
            if Task.isCancelled {
                let pendingKey = plan.nodes.first { !completed.contains($0.key) }?.key ?? "lifecycle"
                return try await Task {
                    try interrupt(
                        plan: plan,
                        group: group,
                        completed: completed,
                        checkpoint: "\(pendingKey):cancelled-before-effect",
                        hint: "Resume the exact fenced operation after inspecting current runtime state."
                    )
                }.value
            }
            let ready = plan.nodes.filter { node in
                !completed.contains(node.key) &&
                    node.dependencies.allSatisfy(completed.contains)
            }
            guard !ready.isEmpty else {
                throw LifecycleSagaError.stateFailure(
                    "Lifecycle DAG has pending nodes but no dependency-ready work."
                )
            }
            let wave: [LifecyclePlanNode]
            do {
                let blocked = try assignedAuthority?.blockedNodes(in: ready, plan: plan, now: Date()) ?? []
                if blocked.isEmpty {
                    wave = Array(ready.prefix(plan.parallelism))
                } else {
                    let blockedKeys = Set(blocked.map(\.key))
                    let steps = try store.operationGroupSteps.load(groupID: group.id).filter { $0.direction == .forward }
                    let latest = Dictionary(grouping: steps, by: \.stepKey).compactMapValues(\.last)
                    // Resolve any effects already in flight before scheduling independent work.
                    let recovery = ready.filter {
                        latest[$0.key]?.status == .started || latest[$0.key]?.status == .failed
                    }
                    let eligible = ready.filter { !blockedKeys.contains($0.key) }
                    if !recovery.isEmpty {
                        wave = Array(recovery.prefix(plan.parallelism))
                    } else if !eligible.isEmpty {
                        wave = Array(eligible.prefix(plan.parallelism))
                    } else {
                        wave = [blocked[0]]
                    }
                }
            } catch let error as ClusterAssignmentStateError where error == .invalidAuthority || error == .staleAssignment {
                return try staleAssignmentHold(plan: plan, group: group, completed: completed)
            }
            switch try await executeWave(
                plan: plan,
                group: group,
                nodes: wave,
                completed: completed,
                normalizedFence: normalizedFence
            ) {
            case .advanced(let nodeKeys):
                guard !nodeKeys.isEmpty else {
                    throw LifecycleSagaError.stateFailure(
                        "Lifecycle wave completed without advancing a dependency-ready node."
                    )
                }
                completed.formUnion(nodeKeys)
            case .terminal(let result):
                return result
            }
        }

        if let hold = try assignedAuthorityHold(plan: plan, group: group, completed: completed) {
            return hold
        }
        if let finalizer,
           group.checkpoint != "finalizer:verified" {
            try finalizerCheckpoint(
                group: group,
                checkpoint: "finalizer:started"
            )
            do {
                try await HostwrightTraceContext.withSpan(
                    .finalizerExecute,
                    attributes: [try? HostwrightTraceAttribute(key: .phase, value: "finalize")]
                        .compactMap { $0 }
                ) {
                    try await finalizer.finalize(
                        context: LifecycleSagaContext(
                            plan: plan,
                            operationID: operationID.lowercased(),
                            groupID: group.id,
                            fencingToken: normalizedFence,
                            leaseOwner: group.lockOwner,
                            attempt: 1
                        )
                    )
                }
            } catch {
                return try interrupt(
                    plan: plan,
                    group: group,
                    completed: completed,
                    checkpoint: "finalizer:failed",
                    hint:
                        "Resume the exact fenced operation after inspecting the lifecycle finalizer."
                )
            }
            try finalizerCheckpoint(
                group: group,
                checkpoint: "finalizer:verified"
            )
        }

        let finishedAt = clock.now()
        try finishOwned(
            group: group,
            status: .succeeded,
            checkpoint: "verified",
            hint: "",
            updatedAt: finishedAt,
            metadata: try jsonObject([
                "lifecyclePlanSchemaVersion": LifecyclePlan.currentSchemaVersion,
                "planSHA256": plan.planSHA256,
                "result": LifecycleSagaExecutionStatus.succeeded.rawValue
            ])
        )
        return result(
            status: .succeeded,
            plan: plan,
            operationID: operationID,
            groupID: group.id,
            checkpoint: "verified",
            completed: completed,
            hint: ""
        )
    }

    private func assignedAuthorityHold(
        plan: LifecyclePlan, group: OperationGroupRecord, completed: Set<String>
    ) throws -> LifecycleSagaExecutionResult? {
        do {
            try assignedAuthority?.requireCurrent()
            return nil
        } catch let error as ClusterAssignmentStateError where error == .invalidAuthority || error == .staleAssignment {
            return try staleAssignmentHold(plan: plan, group: group, completed: completed)
        }
    }

    private func staleAssignmentHold(
        plan: LifecyclePlan, group: OperationGroupRecord, completed: Set<String>
    ) throws -> LifecycleSagaExecutionResult {
        try safeHold(
            plan: plan, group: group, completed: completed, checkpoint: "cluster:context-stale",
            hint: "Worker session or assignment authority changed before the next effect.",
            reasonCode: LifecycleRecoverySafeHoldReason.missingOwnership.rawValue
        )
    }

    private func finalizerCheckpoint(
        group: OperationGroupRecord,
        checkpoint: String
    ) throws {
        guard let lockOwner = group.lockOwner else {
            throw LifecycleSagaError.stateFailure(
                "Lifecycle operation lost its finite lease owner before finalization."
            )
        }
        let now = clock.now()
        try store.operationGroups.recordCheckpointRenewingLease(
            groupID: group.id,
            expectedFencingToken: group.fencingToken,
            expectedLockOwner: lockOwner,
            checkpoint: checkpoint,
            verificationJSONRedacted: try jsonObject([
                "checkpoint": checkpoint
            ]),
            lockExpiresAt: try Self.leaseExpiration(after: now),
            updatedAt: now
        )
    }

    private func executeWave(
        plan: LifecyclePlan,
        group: OperationGroupRecord,
        nodes: [LifecyclePlanNode],
        completed: Set<String>,
        normalizedFence: String
    ) async throws -> LifecycleSagaWaveResult {
        if let hold = try assignedAuthorityHold(plan: plan, group: group, completed: completed) {
            return .terminal(hold)
        }
        let orderedNodes = nodes.sorted { $0.key < $1.key }
        let persistedSteps = try store.operationGroupSteps.load(groupID: group.id)
        let previousStepsByKey = Dictionary(
            grouping: persistedSteps.filter { $0.direction == .forward },
            by: \.stepKey
        )
        var advanced = Set<String>()
        let recoveryCandidates = orderedNodes.compactMap { node
            -> (LifecyclePlanNode, Int)? in
            let previousSteps = previousStepsByKey[node.key] ?? []
            guard let latest = previousSteps.last,
                  latest.status == .started || latest.status == .failed else {
                return nil
            }
            return (node, max(1, attemptCount(previousSteps)))
        }
        let recoveryResults = await observeConcurrently(
            recoveryCandidates,
            plan: plan,
            group: group
        )
        var recoveryEffectNodes: [LifecyclePlanNode] = []
        var recoveryAmbiguousNodes: [LifecyclePlanNode] = []
        for recovery in recoveryResults {
            switch recovery.observation {
            case .satisfied(let verification):
                try recordStep(
                    group: group,
                    node: recovery.node,
                    direction: .forward,
                    status: .succeeded,
                    attempt: recovery.attempt,
                    verification: verification,
                    failure: nil
                )
                advanced.insert(recovery.node.key)
                try checkpoint(
                    group: group,
                    node: recovery.node,
                    suffix: "verified-after-resume",
                    verification: verification
                )
            case .effectPresent:
                recoveryEffectNodes.append(recovery.node)
            case .ambiguous:
                recoveryAmbiguousNodes.append(recovery.node)
            case .noEffect:
                break
            }
        }
        let completedAfterRecovery = completed.union(advanced)
        if let ambiguous = recoveryAmbiguousNodes.first {
            return .terminal(
                try safeHold(
                    plan: plan,
                    group: group,
                    completed: completedAfterRecovery,
                    checkpoint: "\(ambiguous.key):ambiguous-after-resume",
                    hint: "Runtime observation could not prove whether the interrupted effect occurred.",
                    reasonCode: LifecycleRecoverySafeHoldReason.ambiguousEffect.rawValue
                )
            )
        }
        if !recoveryEffectNodes.isEmpty {
            return .terminal(
                try await compensate(
                    plan: plan,
                    group: group,
                    completed: completedAfterRecovery,
                    currentNodes: recoveryEffectNodes,
                    reason: "Interrupted lifecycle effects were observed and require compensation."
                )
            )
        }

        var activeNodes = orderedNodes.filter { !advanced.contains($0.key) }
        var attemptsByKey: [String: Int] = [:]
        for node in activeNodes {
            let startingAttempt = attemptCount(previousStepsByKey[node.key] ?? []) + 1
            guard startingAttempt <= Self.maximumAttempts else {
                return .terminal(
                    try await compensate(
                        plan: plan,
                        group: group,
                        completed: completedAfterRecovery,
                        currentNodes: [],
                        reason: "Lifecycle node \(node.key) exhausted its bounded attempts."
                    )
                )
            }
            attemptsByKey[node.key] = startingAttempt
        }

        while !activeNodes.isEmpty {
            activeNodes.sort { $0.key < $1.key }
            if Task.isCancelled {
                let node = activeNodes[0]
                return .terminal(
                    try await Task {
                        try interrupt(
                            plan: plan,
                            group: group,
                            completed: completed.union(advanced),
                            checkpoint: "\(node.key):cancelled-before-effect",
                            hint: "Resume the exact fenced operation after inspecting current runtime state."
                        )
                    }.value
                )
            }

            let validationInputs = activeNodes.map { node in
                (node, attemptsByKey[node.key] ?? 1)
            }
            let validationResults = await validateConcurrently(
                validationInputs,
                plan: plan,
                fence: normalizedFence
            )
            let staleResults = validationResults.filter {
                !isCurrent(
                    $0.validation,
                    plan: plan,
                    node: $0.node,
                    fence: normalizedFence,
                    groupIdempotencyKey: group.groupIdempotencyKey
                )
            }
            if let stale = staleResults.first {
                for result in staleResults {
                    try recordStep(
                        group: group,
                        node: result.node,
                        direction: .forward,
                        status: .failed,
                        attempt: result.attempt,
                        verification: nil,
                        failure: staleContextFailure(
                            plan: plan,
                            operationID: group.operationID
                        )
                    )
                }
                return .terminal(
                    try safeHold(
                        plan: plan,
                        group: group,
                        completed: completed.union(advanced),
                        checkpoint: "\(stale.node.key):context-stale",
                        hint:
                            "Provider identity, generation, capabilities, ownership, or fencing changed before mutation.",
                        reasonCode: LifecycleRecoverySafeHoldReason.missingOwnership.rawValue
                    )
                )
            }
            if Task.isCancelled {
                let node = activeNodes[0]
                return .terminal(
                    try await Task {
                        try interrupt(
                            plan: plan,
                            group: group,
                            completed: completed.union(advanced),
                            checkpoint: "\(node.key):cancelled-before-effect",
                            hint: "Resume the exact fenced operation after inspecting current runtime state."
                        )
                    }.value
                )
            }

            do {
                if let blocked = try assignedAuthority?.blockedNodes(
                    in: activeNodes, plan: plan, now: Date()
                ).first {
                    return .terminal(try interrupt(
                        plan: plan, group: group, completed: completed.union(advanced),
                        checkpoint: "\(blocked.key):remote-dependency-wait",
                        hint: "Resume this assignment after the control node reports fresh dependency readiness."
                    ))
                }
            } catch let error as ClusterAssignmentStateError where error == .invalidAuthority || error == .staleAssignment {
                return .terminal(try staleAssignmentHold(plan: plan, group: group, completed: completed.union(advanced)))
            }

            for node in activeNodes {
                let attempt = attemptsByKey[node.key] ?? 1
                try recordStep(
                    group: group,
                    node: node,
                    direction: .forward,
                    status: .started,
                    attempt: attempt,
                    verification: nil,
                    failure: nil
                )
                try checkpoint(
                    group: group,
                    node: node,
                    suffix: "effect-pending",
                    verification: nil
                )
            }

            let attemptInputs = activeNodes.map { node in
                (node, attemptsByKey[node.key] ?? 1)
            }
            let attemptResults = await applyAndObserveConcurrently(
                attemptInputs,
                plan: plan,
                group: group
            )
            if Task.isCancelled {
                let completedAfterAttempts = completed.union(advanced)
                return .terminal(
                    try await Task {
                        try safeHold(
                            plan: plan,
                            group: group,
                            completed: completedAfterAttempts,
                            checkpoint: "lifecycle:cancelled-during-effect",
                            hint:
                                "The control connection closed while an effect was pending. " +
                                "Re-observe the exact fenced operation before resuming.",
                            reasonCode:
                                LifecycleRecoverySafeHoldReason.ambiguousEffect.rawValue
                        )
                    }.value
                )
            }
            guard attemptResults.count == attemptInputs.count else {
                throw LifecycleSagaError.stateFailure(
                    "Lifecycle effect execution returned an incomplete result set."
                )
            }
            var retryNodes: [LifecyclePlanNode] = []
            var definitiveFailures: [LifecyclePlanNode] = []
            var cancelledNodes: [LifecyclePlanNode] = []
            var effectPresentNodes: [LifecyclePlanNode] = []
            var ambiguousNodes: [LifecyclePlanNode] = []
            var acceptedWithoutEffectNodes: [LifecyclePlanNode] = []

            for attemptResult in attemptResults {
                switch (attemptResult.outcome, attemptResult.observation) {
                case (_, .satisfied(let verification)):
                    try recordStep(
                        group: group,
                        node: attemptResult.node,
                        direction: .forward,
                        status: .succeeded,
                        attempt: attemptResult.attempt,
                        verification: verification,
                        failure: nil
                    )
                    try checkpoint(
                        group: group,
                        node: attemptResult.node,
                        suffix: "verified",
                        verification: verification
                    )
                    advanced.insert(attemptResult.node.key)
                case (.failed(let failure), .noEffect(let verification)):
                    try recordStep(
                        group: group,
                        node: attemptResult.node,
                        direction: .forward,
                        status: .failed,
                        attempt: attemptResult.attempt,
                        verification: verification,
                        failure: failure
                    )
                    if failure.category == .cancelled {
                        cancelledNodes.append(attemptResult.node)
                    } else if failure.retryDisposition == .safeAfterObservation,
                              attemptResult.attempt < Self.maximumAttempts {
                        attemptsByKey[attemptResult.node.key] = attemptResult.attempt + 1
                        retryNodes.append(attemptResult.node)
                    } else {
                        definitiveFailures.append(attemptResult.node)
                    }
                case (.accepted, .noEffect(let verification)):
                    try recordStep(
                        group: group,
                        node: attemptResult.node,
                        direction: .forward,
                        status: .failed,
                        attempt: attemptResult.attempt,
                        verification: verification,
                        failure: uncertainEffectFailure(
                            plan: plan,
                            operationID: group.operationID,
                            diagnostic:
                                "Provider accepted the mutation but no effect satisfied its postconditions."
                        )
                    )
                    acceptedWithoutEffectNodes.append(attemptResult.node)
                case (_, .effectPresent(let verification)):
                    try recordStep(
                        group: group,
                        node: attemptResult.node,
                        direction: .forward,
                        status: .failed,
                        attempt: attemptResult.attempt,
                        verification: verification,
                        failure: partialEffectFailure(
                            plan: plan,
                            operationID: group.operationID
                        )
                    )
                    effectPresentNodes.append(attemptResult.node)
                case (_, .ambiguous(let verification)):
                    try recordStep(
                        group: group,
                        node: attemptResult.node,
                        direction: .forward,
                        status: .failed,
                        attempt: attemptResult.attempt,
                        verification: verification,
                        failure: uncertainEffectFailure(
                            plan: plan,
                            operationID: group.operationID,
                            diagnostic: "Runtime observation could not prove whether the effect occurred."
                        )
                    )
                    ambiguousNodes.append(attemptResult.node)
                }
            }

            let completedAfterAttempts = completed.union(advanced)
            let restoredHealthFailures = (
                ambiguousNodes + acceptedWithoutEffectNodes +
                    effectPresentNodes + definitiveFailures
            ).filter {
                plan.command == .rollback &&
                    $0.action == .verify &&
                    $0.preconditions.contains {
                        $0.kind == "rollback-restored-revision"
                    }
            }
            if let failedHealth = restoredHealthFailures.sorted(
                by: { $0.key < $1.key }
            ).first {
                return .terminal(
                    try safeHold(
                        plan: plan,
                        group: group,
                        completed: completedAfterAttempts,
                        checkpoint: "\(failedHealth.key):restored-health-safe-hold",
                        hint:
                            "Rollback effects completed, but the exact restored revision did not prove healthy. Preserve all owned resources and inspect the recorded probe evidence.",
                        reasonCode: "rollback.restored-health-failed"
                    )
                )
            }
            if let ambiguous = (ambiguousNodes + acceptedWithoutEffectNodes)
                .sorted(by: { $0.key < $1.key })
                .first {
                let acceptedWithoutEffect = acceptedWithoutEffectNodes.contains {
                    $0.key == ambiguous.key
                }
                let checkpoint = acceptedWithoutEffect
                    ? "\(ambiguous.key):accepted-without-effect"
                    : "\(ambiguous.key):ambiguous-effect"
                let hint = acceptedWithoutEffect
                    ? "The provider accepted the mutation but postcondition observation found no effect."
                    : "Runtime observation cannot prove the effect or its inverse; " +
                        "preserve owned resources for recovery."
                return .terminal(
                    try safeHold(
                        plan: plan,
                        group: group,
                        completed: completedAfterAttempts,
                        checkpoint: checkpoint,
                        hint: hint,
                        reasonCode: LifecycleRecoverySafeHoldReason.ambiguousEffect.rawValue
                    )
                )
            }
            if !effectPresentNodes.isEmpty {
                return .terminal(
                    try await compensate(
                        plan: plan,
                        group: group,
                        completed: completedAfterAttempts,
                        currentNodes: effectPresentNodes,
                        reason: "Lifecycle effects did not satisfy their postconditions."
                    )
                )
            }
            if !definitiveFailures.isEmpty {
                return .terminal(
                    try await compensate(
                        plan: plan,
                        group: group,
                        completed: completedAfterAttempts,
                        currentNodes: [],
                        reason: "Lifecycle effects failed without an observed effect."
                    )
                )
            }
            if let cancelled = cancelledNodes.sorted(by: { $0.key < $1.key }).first {
                return .terminal(
                    try await Task {
                        try interrupt(
                            plan: plan,
                            group: group,
                            completed: completedAfterAttempts,
                            checkpoint: "\(cancelled.key):cancelled-no-effect",
                            hint: "No effect was observed; resume the exact fenced operation when ready."
                        )
                    }.value
                )
            }
            activeNodes = retryNodes
        }
        return .advanced(advanced)
    }

    private func observeConcurrently(
        _ inputs: [(LifecyclePlanNode, Int)],
        plan: LifecyclePlan,
        group: OperationGroupRecord
    ) async -> [LifecycleSagaRecoveryResult] {
        let effects = effects
        return await withTaskGroup(
            of: LifecycleSagaRecoveryResult.self,
            returning: [LifecycleSagaRecoveryResult].self
        ) { tasks in
            for (node, attempt) in inputs {
                let context = context(plan: plan, group: group, attempt: attempt)
                tasks.addTask {
                    LifecycleSagaRecoveryResult(
                        node: node,
                        attempt: attempt,
                        observation: await HostwrightTraceContext.withSpan(
                            .providerObserve,
                            attributes: [try? HostwrightTraceAttribute(key: .phase, value: "observe")]
                                .compactMap { $0 }
                        ) {
                            await effects.observe(node: node, context: context)
                        }
                    )
                }
            }
            var results: [LifecycleSagaRecoveryResult] = []
            for await result in tasks {
                results.append(result)
            }
            return results.sorted { $0.node.key < $1.node.key }
        }
    }

    private func validateConcurrently(
        _ inputs: [(LifecyclePlanNode, Int)],
        plan: LifecyclePlan,
        fence: String
    ) async -> [LifecycleSagaValidationResult] {
        let validator = validator
        return await withTaskGroup(
            of: LifecycleSagaValidationResult.self,
            returning: [LifecycleSagaValidationResult].self
        ) { tasks in
            for (node, attempt) in inputs {
                tasks.addTask {
                    LifecycleSagaValidationResult(
                        node: node,
                        attempt: attempt,
                        validation: await HostwrightTraceContext.withSpan(.healthEvaluate) {
                            await validator.validate(
                                plan: plan,
                                node: node,
                                expectedFencingToken: fence
                            )
                        }
                    )
                }
            }
            var results: [LifecycleSagaValidationResult] = []
            for await result in tasks {
                results.append(result)
            }
            return results.sorted { $0.node.key < $1.node.key }
        }
    }

    private func applyAndObserveConcurrently(
        _ inputs: [(LifecyclePlanNode, Int)],
        plan: LifecyclePlan,
        group: OperationGroupRecord
    ) async -> [LifecycleSagaAttemptResult] {
        let effects = effects
        return await withTaskGroup(
            of: LifecycleSagaAttemptResult.self,
            returning: [LifecycleSagaAttemptResult].self
        ) { tasks in
            for (node, attempt) in inputs {
                let context = context(plan: plan, group: group, attempt: attempt)
                tasks.addTask {
                    let outcome = await HostwrightTraceContext.withSpan(
                        .providerApply,
                        attributes: [try? HostwrightTraceAttribute(key: .phase, value: "apply")]
                            .compactMap { $0 }
                    ) {
                        await effects.apply(node: node, context: context)
                    }
                    let observation = await HostwrightTraceContext.withSpan(
                        .providerObserve,
                        attributes: [try? HostwrightTraceAttribute(key: .phase, value: "observe")]
                            .compactMap { $0 }
                    ) {
                        await effects.observe(node: node, context: context)
                    }
                    return LifecycleSagaAttemptResult(
                        node: node,
                        attempt: attempt,
                        outcome: outcome,
                        observation: observation
                    )
                }
            }
            var results: [LifecycleSagaAttemptResult] = []
            for await result in tasks {
                results.append(result)
            }
            return results.sorted { $0.node.key < $1.node.key }
        }
    }

    private func prepareGroup(
        plan: LifecyclePlan,
        operationID: String,
        groupID: String,
        fencingToken: String,
        lockOwner: String,
        lockExpiresAt: String?,
        groupIdempotencyKey: String,
        allowFailedSafeHoldResume: Bool
    ) throws -> OperationGroupRecord {
        let now = clock.now()
        let renewedLease = try lockExpiresAt ??
            Self.leaseExpiration(after: now)
        guard renewedLease > now else {
            throw LifecycleSagaError.stateFailure(
                "Lifecycle operation lease must expire after its acquisition timestamp."
            )
        }
        if let latest = try store.operationGroups.latest(groupIdempotencyKey: groupIdempotencyKey) {
            guard latest.planHash == plan.planSHA256,
                  latest.fencingToken == fencingToken else {
                throw LifecycleSagaError.persistedPlanMismatch
            }
            switch latest.status {
            case .active:
                switch try store.operationGroups.reclaimExpiredActive(
                    groupID: latest.id,
                    expectedPlanHash: plan.planSHA256,
                    expectedFencingToken: fencingToken,
                    lockOwner: lockOwner,
                    lockExpiresAt: renewedLease,
                    currentTimestamp: now
                ) {
                case .reclaimed(let reclaimed):
                    return reclaimed
                case .activeUnexpired:
                    throw LifecycleSagaError.operationConflict(existingGroupID: latest.id)
                }
            case .succeeded:
                return latest
            case .interrupted:
                return try store.operationGroups.resumeInterrupted(
                    groupID: latest.id,
                    expectedFencingToken: fencingToken,
                    lockOwner: lockOwner,
                    lockExpiresAt: renewedLease,
                    updatedAt: now
                )
            case .failed:
                if allowFailedSafeHoldResume {
                    guard latest.id == groupID else {
                        throw LifecycleSagaError.persistedPlanMismatch
                    }
                    return try store.operationGroups.resumeFailedSafeHold(
                        groupID: latest.id,
                        expectedPlanHash: plan.planSHA256,
                        expectedFencingToken: fencingToken,
                        lockOwner: lockOwner,
                        lockExpiresAt: renewedLease,
                        updatedAt: now
                    )
                }
                return latest
            }
        }

        let compensationJSON = try jsonArray(
            plan.nodes.compactMap { node -> [String: Any]? in
                guard let compensation = node.compensation else { return nil }
                return [
                    "nodeKey": node.key,
                    "action": compensation.action.rawValue,
                    "timeoutSeconds": compensation.timeoutSeconds
                ]
            }
        )
        let record = OperationGroupRecord(
            id: groupID,
            operationID: operationID,
            groupKind: "lifecycle-v1",
            projectID: plan.projectID,
            serviceName: nil,
            plannedActionType: plan.command.rawValue,
            status: .active,
            groupIdempotencyKey: groupIdempotencyKey,
            planHash: plan.planSHA256,
            checkpoint: "intent-persisted",
            lockOwner: lockOwner,
            lockExpiresAt: renewedLease,
            rollbackAvailable: plan.nodes.contains { $0.compensation != nil },
            manualRecoveryHintRedacted: "",
            createdAt: now,
            updatedAt: now,
            metadataJSONRedacted: try jsonObject([
                "lifecyclePlanSchemaVersion": LifecyclePlan.currentSchemaVersion,
                "providerID": plan.providerID.rawValue,
                "providerGeneration": plan.providerGeneration,
                "capabilitySHA256": plan.capabilitySHA256,
                "parallelism": plan.parallelism
            ]),
            fencingToken: fencingToken,
            intentJSONRedacted: try LifecyclePersistedIntentCodec.encode(
                plan,
                recoveryStateJSONRedacted: recoveryStateJSONRedacted
            ),
            compensationJSONRedacted: compensationJSON,
            verificationJSONRedacted: try jsonObject([
                "checkpoint": "intent-persisted",
                "completedNodeKeys": []
            ])
        )
        let acquired = try store.operationGroups.acquire(record, currentTimestamp: now)
        if let group = acquired.acquired {
            return group
        }
        if let existing = acquired.existingActive {
            throw LifecycleSagaError.operationConflict(existingGroupID: existing.id)
        }
        throw LifecycleSagaError.stateFailure("Operation group acquisition produced no result.")
    }

    private func completedNodeKeys(groupID: String) throws -> Set<String> {
        let steps = try store.operationGroupSteps.load(groupID: groupID)
        let latestByKey = Dictionary(
            grouping: steps.filter { $0.direction == .forward },
            by: \.stepKey
        ).compactMapValues(\.last)
        return Set(
            latestByKey.compactMap { key, value in
                value.status == .succeeded ? key : nil
            }
        )
    }

    private func attemptCount(_ steps: [OperationGroupStepRecord]) -> Int {
        steps.filter { $0.status == .started }.count
    }

    private func context(
        plan: LifecyclePlan,
        group: OperationGroupRecord,
        attempt: Int,
        direction: OperationGroupStepDirection = .forward
    ) -> LifecycleSagaContext {
        LifecycleSagaContext(
            plan: plan,
            operationID: group.operationID,
            groupID: group.id,
            fencingToken: group.fencingToken,
            leaseOwner: group.lockOwner,
            attempt: attempt,
            direction: direction
        )
    }

    private func isCurrent(
        _ validation: LifecycleSagaValidation,
        plan: LifecyclePlan,
        node: LifecyclePlanNode,
        fence: String,
        groupIdempotencyKey: String
    ) -> Bool {
        validation.providerID == plan.providerID &&
            validation.providerGeneration == plan.providerGeneration &&
            validation.capabilitySHA256 == plan.capabilitySHA256 &&
            validation.projectResourceUUID.lowercased() == plan.projectResourceUUID &&
            validation.projectGeneration == plan.projectGeneration &&
            validation.fencingToken.lowercased() == fence &&
            (node.fencingToken == fence ||
                groupIdempotencyKey != plan.planSHA256) &&
            validation.ownershipVerified
    }

    private func staleContextFailure(
        plan: LifecyclePlan,
        operationID: String
    ) -> RuntimeNormalizedFailure {
        RuntimeNormalizedFailure(
            category: .staleCapability,
            retryDisposition: .never,
            recoveryDisposition: .none,
            providerID: plan.providerID.rawValue,
            providerVersion: "bound-generation-\(plan.providerGeneration)",
            operationID: operationID,
            diagnostic: "Lifecycle mutation context changed before the external effect.",
            guidance: "Re-observe and generate a new confirmed lifecycle plan."
        )
    }

    private func partialEffectFailure(
        plan: LifecyclePlan,
        operationID: String
    ) -> RuntimeNormalizedFailure {
        RuntimeNormalizedFailure(
            category: .partialEffect,
            retryDisposition: .resumeFromCheckpoint,
            recoveryDisposition: .compensate,
            providerID: plan.providerID.rawValue,
            providerVersion: "bound-generation-\(plan.providerGeneration)",
            operationID: operationID,
            diagnostic: "Lifecycle effect exists but did not satisfy its postconditions.",
            guidance: "Use the recorded compensation checkpoint and exact ownership evidence."
        )
    }

    private func uncertainEffectFailure(
        plan: LifecyclePlan,
        operationID: String,
        diagnostic: String
    ) -> RuntimeNormalizedFailure {
        RuntimeNormalizedFailure(
            category: .ambiguousEffect,
            retryDisposition: .never,
            recoveryDisposition: .reobserve,
            providerID: plan.providerID.rawValue,
            providerVersion: "bound-generation-\(plan.providerGeneration)",
            operationID: operationID,
            diagnostic: diagnostic,
            guidance: "Preserve the fenced checkpoint and re-observe before any new mutation."
        )
    }

    private func recordStep(
        group: OperationGroupRecord,
        node: LifecyclePlanNode,
        direction: OperationGroupStepDirection,
        status: OperationGroupStepStatus,
        attempt: Int,
        verification: LifecycleNodeVerification?,
        failure: RuntimeNormalizedFailure?
    ) throws {
        let now = clock.now()
        var metadata: [String: Any] = [
            "attempt": attempt,
            "planNodeIdempotencyKey": node.idempotencyKey,
            "providerID": group.metadataJSONRedacted.contains("providerID")
                ? "bound"
                : "unknown"
        ]
        if let verification {
            metadata["verificationSummary"] = verification.summaryRedacted
            metadata["observationSHA256"] = verification.observationSHA256
        }
        if let failure {
            metadata["failureCategory"] = failure.category.rawValue
            metadata["retryDisposition"] = failure.retryDisposition.rawValue
            metadata["recoveryDisposition"] = failure.recoveryDisposition.rawValue
        }
        try store.operationGroupSteps.append(
            OperationGroupStepRecord(
                id: HostwrightResourceUUID.generate(),
                groupID: group.id,
                stepKey: node.key,
                direction: direction,
                plannedActionType: direction == .forward
                    ? node.action.rawValue
                    : (node.compensation?.action.rawValue ?? "none"),
                serviceName: node.serviceName,
                resourceIdentifier: node.resourceIdentifier,
                stepIdempotencyKey: "\(node.idempotencyKey):\(direction.rawValue):\(attempt)",
                status: status,
                startedAt: status == .started ? now : nil,
                updatedAt: now,
                finishedAt: status == .started ? nil : now,
                lastErrorRedacted: failure?.diagnostic,
                manualRecoveryHintRedacted: failure?.guidance ?? "",
                metadataJSONRedacted: try jsonObject(metadata)
            ),
            expectedFencingToken: group.fencingToken,
            expectedLockOwner: group.lockOwner ?? ""
        )
    }

    private func checkpoint(
        group: OperationGroupRecord,
        node: LifecyclePlanNode,
        suffix: String,
        verification: LifecycleNodeVerification?
    ) throws {
        var payload: [String: Any] = [
            "nodeKey": node.key,
            "checkpoint": "\(node.key):\(suffix)"
        ]
        if let verification {
            payload["summary"] = verification.summaryRedacted
            payload["observationSHA256"] = verification.observationSHA256
        }
        guard let lockOwner = group.lockOwner else {
            throw LifecycleSagaError.stateFailure(
                "Lifecycle operation lost its finite lease owner before checkpoint."
            )
        }
        let now = clock.now()
        try store.operationGroups.recordCheckpointRenewingLease(
            groupID: group.id,
            expectedFencingToken: group.fencingToken,
            expectedLockOwner: lockOwner,
            checkpoint: "\(node.key):\(suffix)",
            verificationJSONRedacted: try jsonObject(payload),
            lockExpiresAt: try Self.leaseExpiration(after: now),
            updatedAt: now
        )
    }

    private static func leaseExpiration(after timestamp: String) throws -> String {
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: timestamp) else {
            throw LifecycleSagaError.stateFailure(
                "Lifecycle operation clock did not produce a valid ISO-8601 timestamp."
            )
        }
        return formatter.string(
            from: date.addingTimeInterval(TimeInterval(leaseDurationSeconds))
        )
    }

    private func compensate(
        plan: LifecyclePlan,
        group: OperationGroupRecord,
        completed: Set<String>,
        currentNodes: [LifecyclePlanNode],
        reason: String
    ) async throws -> LifecycleSagaExecutionResult {
        if plan.clusterScope != nil {
            return try safeHold(
                plan: plan, group: group, completed: completed, checkpoint: "cluster:compensation-safe-hold",
                hint: reason, reasonCode: LifecycleRecoverySafeHoldReason.planningIncomplete.rawValue
            )
        }
        let affectedKeys = completed.union(currentNodes.map(\.key))
        let affected = plan.nodes.filter { affectedKeys.contains($0.key) }
        if let irreversible = affected.first(where: { $0.action == .runHook }) {
            return try safeHold(
                plan: plan,
                group: group,
                completed: completed,
                checkpoint: "\(irreversible.key):irreversible-effect-safe-hold",
                hint:
                    "\(reason) Hook \(irreversible.key) completed and its external effects cannot be inverted safely.",
                reasonCode: LifecycleRecoverySafeHoldReason.irreversibleEffect.rawValue
            )
        }
        let rollbackStepsByKey = Dictionary(
            grouping: try store.operationGroupSteps.load(groupID: group.id)
                .filter { $0.direction == .rollback },
            by: \.stepKey
        )
        let compensationOrder = plan.command == .update
            ? try LifecycleRollbackPlanner.compensationOrder(sourceNodes: plan.nodes, effectedNodes: affected)
            : Array(affected.reversed())
        for node in compensationOrder where node.action.mutatesRuntime {
            guard let compensation = node.compensation else {
                return try safeHold(
                    plan: plan,
                    group: group,
                    completed: completed,
                    checkpoint: "\(node.key):compensation-unavailable",
                    hint: "\(reason) The exact inverse is unavailable; preserve state and owned resources.",
                    reasonCode: LifecycleRecoverySafeHoldReason.missingInverse.rawValue
                )
            }
            let previousRollbackSteps = rollbackStepsByKey[node.key] ?? []
            if let latest = previousRollbackSteps.last {
                guard latest.plannedActionType == compensation.action.rawValue else {
                    return try safeHold(
                        plan: plan,
                        group: group,
                        completed: completed,
                        checkpoint: "\(node.key):compensation-record-mismatch",
                        hint:
                            "\(reason) The persisted compensation action does not match the exact planned inverse.",
                        reasonCode: LifecycleRecoverySafeHoldReason.missingInverse.rawValue
                    )
                }
                if latest.status == .succeeded {
                    continue
                }
            }
            let attempt = attemptCount(previousRollbackSteps) + 1
            if let latest = previousRollbackSteps.last,
               latest.status == .started || latest.status == .failed {
                let compensatingNode = try compensationNode(
                    for: node,
                    compensation: compensation
                )
                let observation = await HostwrightTraceContext.withSpan(
                    .providerObserve,
                    attributes: [try? HostwrightTraceAttribute(key: .phase, value: "observe")]
                        .compactMap { $0 }
                ) {
                    await effects.observe(
                        node: compensatingNode,
                        context: context(
                            plan: plan,
                            group: group,
                            attempt: max(1, attempt - 1),
                            direction: .rollback
                        )
                    )
                }
                switch observation {
                case .satisfied(let verification):
                    try recordStep(
                        group: group,
                        node: node,
                        direction: .rollback,
                        status: .succeeded,
                        attempt: max(1, attempt - 1),
                        verification: verification,
                        failure: nil
                    )
                    try checkpoint(
                        group: group,
                        node: node,
                        suffix: "compensated",
                        verification: verification
                    )
                    continue
                case .noEffect:
                    break
                case .effectPresent, .ambiguous:
                    return try safeHold(
                        plan: plan,
                        group: group,
                        completed: completed,
                        checkpoint: "\(node.key):compensation-ambiguous-after-resume",
                        hint:
                            "\(reason) Re-observation could not prove whether the interrupted compensation completed.",
                        reasonCode: LifecycleRecoverySafeHoldReason.ambiguousEffect.rawValue
                    )
                }
            }
            guard attempt <= Self.maximumAttempts else {
                return try safeHold(
                    plan: plan,
                    group: group,
                    completed: completed,
                    checkpoint: "\(node.key):compensation-attempts-exhausted",
                    hint:
                        "\(reason) Compensation exhausted its bounded attempts; preserve the checkpoint for operator recovery.",
                    reasonCode: LifecycleRecoverySafeHoldReason.compensationFailed.rawValue
                )
            }
            let validation = await HostwrightTraceContext.withSpan(.healthEvaluate) {
                await validator.validate(
                    plan: plan,
                    node: node,
                    expectedFencingToken: group.fencingToken
                )
            }
            guard isCurrent(
                validation,
                plan: plan,
                node: node,
                fence: group.fencingToken,
                groupIdempotencyKey: group.groupIdempotencyKey
            ) else {
                return try safeHold(
                    plan: plan,
                    group: group,
                    completed: completed,
                    checkpoint: "\(node.key):compensation-context-stale",
                    hint: "\(reason) Compensation refused because ownership or fencing changed.",
                    reasonCode: LifecycleRecoverySafeHoldReason.missingOwnership.rawValue
                )
            }
            try recordStep(
                group: group,
                node: node,
                direction: .rollback,
                status: .started,
                attempt: attempt,
                verification: nil,
                failure: nil
            )
            try checkpoint(
                group: group,
                node: node,
                suffix: "compensation-pending",
                verification: nil
            )
            let outcome = await HostwrightTraceContext.withSpan(
                .rollbackCompensate,
                attributes: [try? HostwrightTraceAttribute(key: .phase, value: "compensate")]
                    .compactMap { $0 }
            ) {
                await effects.compensate(
                    compensation: compensation,
                    node: node,
                    context: context(
                        plan: plan,
                        group: group,
                        attempt: attempt,
                        direction: .rollback
                    )
                )
            }
            switch outcome {
            case .compensated(let verification):
                try recordStep(
                    group: group,
                    node: node,
                    direction: .rollback,
                    status: .succeeded,
                    attempt: attempt,
                    verification: verification,
                    failure: nil
                )
                try checkpoint(
                    group: group,
                    node: node,
                    suffix: "compensated",
                    verification: verification
                )
            case .failed(let failure):
                try recordStep(
                    group: group,
                    node: node,
                    direction: .rollback,
                    status: .failed,
                    attempt: attempt,
                    verification: nil,
                    failure: failure
                )
                return try safeHold(
                    plan: plan,
                    group: group,
                    completed: completed,
                    checkpoint: "\(node.key):compensation-failed",
                    hint: "\(reason) Compensation failed; preserve the checkpoint for operator recovery.",
                    reasonCode: LifecycleRecoverySafeHoldReason.compensationFailed.rawValue
                )
            }
        }
        var restoredHealth = "not-required"
        if let verifier = effects as? any LifecycleSagaCompensationVerifying {
            switch await verifier.verifyCompensation(
                plan: plan,
                context: context(
                    plan: plan,
                    group: group,
                    attempt: 1,
                    direction: .rollback
                )
            ) {
            case .verified(let verification):
                guard let lockOwner = group.lockOwner else {
                    throw LifecycleSagaError.stateFailure(
                        "Lifecycle compensation lost its finite lease before restored-health verification."
                    )
                }
                let now = clock.now()
                try store.operationGroups.recordCheckpointRenewingLease(
                    groupID: group.id,
                    expectedFencingToken: group.fencingToken,
                    expectedLockOwner: lockOwner,
                    checkpoint: "rollback-restored-health-verified",
                    verificationJSONRedacted: try jsonObject([
                        "reasonCode": "rollback.restored-health-verified",
                        "summary": verification.summaryRedacted,
                        "observationSHA256": verification.observationSHA256 ?? ""
                    ]),
                    lockExpiresAt: try Self.leaseExpiration(after: now),
                    updatedAt: now
                )
                restoredHealth = "verified"
            case .safeHold(let reasonCode, let hintRedacted):
                return try safeHold(
                    plan: plan,
                    group: group,
                    completed: completed,
                    checkpoint: "rollback-restored-health-safe-hold",
                    hint: hintRedacted,
                    reasonCode: reasonCode
                )
            }
        }
        try finishOwned(
            group: group,
            status: .failed,
            checkpoint: "compensated",
            hint: reason,
            updatedAt: clock.now(),
            metadata: try jsonObject([
                "result": LifecycleSagaExecutionStatus.compensated.rawValue,
                "planSHA256": plan.planSHA256,
                "restoredHealth": restoredHealth
            ])
        )
        return result(
            status: .compensated,
            plan: plan,
            operationID: group.operationID,
            groupID: group.id,
            checkpoint: "compensated",
            completed: completed,
            hint: reason
        )
    }

    private func compensationNode(
        for node: LifecyclePlanNode,
        compensation: LifecycleCompensation
    ) throws -> LifecyclePlanNode {
        try LifecyclePlanNode(
            key: node.key,
            action: compensation.action,
            serviceName: node.serviceName,
            resourceIdentifier: node.resourceIdentifier,
            resourceUUID: node.resourceUUID,
            resourceGeneration: node.resourceGeneration,
            fencingToken: node.fencingToken,
            dependencies: [],
            preconditions: compensation.preconditions,
            postconditions: [],
            timeoutSeconds: compensation.timeoutSeconds,
            compensation: nil,
            desiredSpecificationJSONRedacted:
                node.desiredSpecificationJSONRedacted
        )
    }

    private func interrupt(
        plan: LifecyclePlan,
        group: OperationGroupRecord,
        completed: Set<String>,
        checkpoint: String,
        hint: String
    ) throws -> LifecycleSagaExecutionResult {
        try finishOwned(
            group: group,
            status: .interrupted,
            checkpoint: checkpoint,
            hint: hint,
            updatedAt: clock.now(),
            metadata: try jsonObject([
                "result": LifecycleSagaExecutionStatus.interrupted.rawValue,
                "planSHA256": plan.planSHA256
            ])
        )
        return result(
            status: .interrupted,
            plan: plan,
            operationID: group.operationID,
            groupID: group.id,
            checkpoint: checkpoint,
            completed: completed,
            hint: hint
        )
    }

    private func safeHold(
        plan: LifecyclePlan,
        group: OperationGroupRecord,
        completed: Set<String>,
        checkpoint: String,
        hint: String,
        reasonCode: String? = nil
    ) throws -> LifecycleSagaExecutionResult {
        var metadata: [String: Any] = [
            "result": LifecycleSagaExecutionStatus.safeHold.rawValue,
            "planSHA256": plan.planSHA256
        ]
        if let reasonCode {
            metadata["reasonCode"] = reasonCode
        }
        try finishOwned(
            group: group,
            status: .failed,
            checkpoint: checkpoint,
            hint: hint,
            updatedAt: clock.now(),
            metadata: try jsonObject(metadata)
        )
        return result(
            status: .safeHold,
            plan: plan,
            operationID: group.operationID,
            groupID: group.id,
            checkpoint: checkpoint,
            completed: completed,
            hint: hint,
            reasonCode: reasonCode
        )
    }

    private func finishOwned(
        group: OperationGroupRecord,
        status: OperationGroupStatus,
        checkpoint: String,
        hint: String,
        updatedAt: String,
        metadata: String
    ) throws {
        guard let expectedOwner = group.lockOwner,
              let current = try store.operationGroups.load(id: group.id),
              current.status == .active,
              current.fencingToken == group.fencingToken,
              current.lockOwner == expectedOwner,
              let currentExpiry = current.lockExpiresAt else {
            throw LifecycleSagaError.stateFailure(
                "Lifecycle terminal transition lost its exact fenced executor lease."
            )
        }
        try store.operationGroups.finishExactLease(
            groupID: group.id,
            expectedFencingToken: group.fencingToken,
            expectedLockOwner: expectedOwner,
            expectedLockExpiresAt: currentExpiry,
            status: status,
            checkpoint: checkpoint,
            manualRecoveryHintRedacted: hint,
            updatedAt: updatedAt,
            metadataJSONRedacted: metadata
        )
    }

    private func result(
        status: LifecycleSagaExecutionStatus,
        plan: LifecyclePlan,
        operationID: String,
        groupID: String,
        checkpoint: String,
        completed: Set<String>,
        hint: String,
        reasonCode: String? = nil
    ) -> LifecycleSagaExecutionResult {
        result(
            status: status,
            plan: plan,
            operationID: operationID,
            groupID: groupID,
            checkpoint: checkpoint,
            completed: completed.sorted(),
            hint: hint,
            reasonCode: reasonCode
        )
    }

    private func result(
        status: LifecycleSagaExecutionStatus,
        plan: LifecyclePlan,
        operationID: String,
        groupID: String,
        checkpoint: String,
        completed: [String],
        hint: String,
        reasonCode: String? = nil
    ) -> LifecycleSagaExecutionResult {
        LifecycleSagaExecutionResult(
            status: status,
            operationID: operationID,
            groupID: groupID,
            planSHA256: plan.planSHA256,
            checkpoint: checkpoint,
            completedNodeKeys: completed.sorted(),
            recoveryHintRedacted: RuntimeRedactionPolicy.default.redact(hint),
            recoveryReasonCode: reasonCode
        )
    }

    private func jsonObject(_ object: [String: Any]) throws -> String {
        try json(object)
    }

    private func jsonArray(_ array: [[String: Any]]) throws -> String {
        try json(array)
    }

    private func json(_ value: Any) throws -> String {
        guard JSONSerialization.isValidJSONObject(value) else {
            throw LifecycleSagaError.stateFailure("Lifecycle saga metadata was not valid JSON.")
        }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        guard let string = String(data: data, encoding: .utf8) else {
            throw LifecycleSagaError.stateFailure("Lifecycle saga metadata was not UTF-8.")
        }
        return string
    }
}
