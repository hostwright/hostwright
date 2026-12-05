import Foundation
import HostwrightCore
import HostwrightRuntime
import HostwrightState

package struct LifecycleCompletionCheckpoint: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let nodeKey: String?
    let nodeSHA256: String?
    package let diagnosticRedacted: String
}

package struct LifecycleCompletionCheckpointStore: Sendable {
    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) {
        self.store = store
    }

    package func save(
        _ status: OperationGroupStepStatus, node: LifecyclePlanNode, groupID: String, fence: String,
        diagnostic: String, timestamp: String
    ) throws {
        let checkpoint = LifecycleCompletionCheckpoint(
            schemaVersion: 2, nodeKey: nil, nodeSHA256: Self.nodeSHA256(node),
            diagnosticRedacted: RuntimeRedactionPolicy.default.redact(diagnostic)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let metadata = String(decoding: try encoder.encode(checkpoint), as: UTF8.self)
        try store.operationGroupSteps.append(
            OperationGroupStepRecord(
                id: HostwrightResourceUUID.generate(), groupID: groupID, stepKey: Self.stepKey(node),
                direction: .forward, plannedActionType: "completion-checkpoint", serviceName: node.serviceName,
                resourceIdentifier: node.resourceIdentifier, stepIdempotencyKey: Self.idempotency(node, status: status), status: status,
                startedAt: status == .started ? timestamp : nil, updatedAt: timestamp, finishedAt: status == .started ? nil : timestamp,
                lastErrorRedacted: status == .failed ? checkpoint.diagnosticRedacted : nil,
                manualRecoveryHintRedacted: status == .failed
                    ? "Preserve safe hold because a zero init-process exit was not proved." : "",
                metadataJSONRedacted: metadata
            ),
            expectedFencingToken: fence
        )
    }

    package func load(
        node: LifecyclePlanNode, groupID: String
    ) throws -> (OperationGroupStepStatus, LifecycleCompletionCheckpoint)? {
        guard let record = try store.operationGroupSteps.latest(groupID: groupID, stepKey: Self.stepKey(node)) else { return nil }
        guard record.direction == .forward, record.plannedActionType == "completion-checkpoint",
              record.resourceIdentifier == node.resourceIdentifier, record.serviceName == node.serviceName,
              record.stepIdempotencyKey == Self.idempotency(node, status: record.status),
              let checkpoint = try? JSONDecoder().decode(
                  LifecycleCompletionCheckpoint.self, from: Data(record.metadataJSONRedacted.utf8)
              ) else { throw LifecycleCompletionCheckpointError.invalidRecord }
        switch checkpoint.schemaVersion {
        case 1 where checkpoint.nodeSHA256 == nil &&
            (checkpoint.nodeKey == node.key || checkpoint.nodeKey == RuntimeRedactionPolicy.default.replacement):
            break
        case 2 where checkpoint.nodeKey == nil && checkpoint.nodeSHA256 == Self.nodeSHA256(node):
            break
        default:
            throw LifecycleCompletionCheckpointError.invalidRecord
        }
        return (record.status, checkpoint)
    }

    private static func stepKey(_ node: LifecyclePlanNode) -> String {
        "completion-\(nodeSHA256(node))"
    }

    private static func nodeSHA256(_ node: LifecyclePlanNode) -> String {
        LifecycleCanonicalJSON.sha256(Data(node.key.utf8))
    }

    private static func idempotency(_ node: LifecyclePlanNode, status: OperationGroupStepStatus) -> String {
        "completion:\(LifecycleCanonicalJSON.sha256(Data("\(node.key):\(status.rawValue)".utf8)))"
    }
}

private enum LifecycleCompletionCheckpointError: Error {
    case invalidRecord
}
