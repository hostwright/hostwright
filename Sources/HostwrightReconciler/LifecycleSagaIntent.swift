import Foundation
import HostwrightCore
import HostwrightState

extension LifecycleSagaExecutor {
    package static func acceptedWorkerIntent(_ plan: LifecyclePlan) throws -> OperationGroupRecord {
        guard let scope = plan.clusterScope,
              plan.command == .up || (plan.command == .start && scope.start != nil) || (plan.command == .down && scope.down != nil) ||
                  (plan.command == .stop && (scope.down != nil || scope.supersededStop != nil)) ||
                  (plan.command == .remove && scope.down == nil && scope.supersededStop == nil) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return try intentRecord(
            plan: plan, operationID: scope.operationUUID.uuidString.lowercased(),
            groupID: HostwrightResourceUUID.legacy(kind: "lifecycle-group", identifier: plan.planSHA256),
            fencingToken: scope.fencingToken.uuidString.lowercased(), groupIdempotencyKey: plan.planSHA256,
            lockOwner: nil, lockExpiresAt: nil, recoveryStateJSONRedacted: nil, now: LifecycleSystemClock().now()
        )
    }

    static func intentRecord(
        plan: LifecyclePlan, operationID: String, groupID: String, fencingToken: String, groupIdempotencyKey: String,
        lockOwner: String?, lockExpiresAt: String?, recoveryStateJSONRedacted: String?, now: String
    ) throws -> OperationGroupRecord {
        let compensationJSON = try json(
            plan.nodes.compactMap { node -> [String: Any]? in
                guard let compensation = node.compensation else { return nil }
                return [
                    "nodeKey": node.key,
                    "action": compensation.action.rawValue,
                    "timeoutSeconds": compensation.timeoutSeconds
                ]
            }
        )
        return OperationGroupRecord(
            id: groupID,
            operationID: operationID,
            groupKind: "lifecycle-v1",
            projectID: plan.projectID,
            serviceName: nil,
            plannedActionType: plan.command.rawValue,
            status: lockOwner == nil ? .interrupted : .active,
            groupIdempotencyKey: groupIdempotencyKey,
            planHash: plan.planSHA256,
            checkpoint: "intent-persisted",
            lockOwner: lockOwner,
            lockExpiresAt: lockExpiresAt,
            rollbackAvailable: plan.nodes.contains { $0.compensation != nil },
            manualRecoveryHintRedacted: "",
            createdAt: now,
            updatedAt: now,
            metadataJSONRedacted: try json([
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
            verificationJSONRedacted: try json([
                "checkpoint": "intent-persisted",
                "completedNodeKeys": []
            ])
        )
    }

    static func json(_ value: Any) throws -> String {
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
