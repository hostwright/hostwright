import Foundation

public struct ContainerizationHelperRunPayload: Codable, Equatable, Sendable {
    package static let timeoutRange: ClosedRange<Int64> = 1...300
    package let instance: ContainerizationHelperInstancePayload
    package let timeoutSeconds: Int64

    package init(instance: ContainerizationHelperInstancePayload, timeoutSeconds: Int64) {
        self.instance = instance
        self.timeoutSeconds = timeoutSeconds
    }

    package func requireMatching(_ context: RuntimeMutationContext) throws {
        try instance.requireMatching(context)
        guard Self.timeoutRange.contains(timeoutSeconds),
              RuntimeInventoryInitExit.isValidOperationID(context.operationID) else {
            throw ContainerizationHelperServiceError.invalidPayload
        }
    }

    func matchesExit(_ result: RuntimeExitedInstance, context: RuntimeMutationContext) -> Bool {
        result.isValid && UUID(uuidString: result.runtimeInstanceID) == instance.runtimeInstanceUUID &&
            result.initExit.operationID == context.operationID
    }
}
