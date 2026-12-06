public struct PlannedRuntimeAction: Equatable, Sendable {
    public let kind: PlannedRuntimeActionKind
    public let identity: RuntimeServiceIdentity
    public let resourceIdentifier: String
    public let isDestructive: Bool
    public let requiresProcessCompletion: Bool
    public let expectedExitedInstance: RuntimeExitedInstance?
    public let stopWitness: RuntimeStopWitness?
    public let summary: String
    public let desiredService: DesiredRuntimeService?

    public init(
        kind: PlannedRuntimeActionKind,
        identity: RuntimeServiceIdentity,
        resourceIdentifier: String,
        isDestructive: Bool,
        requiresProcessCompletion: Bool = false,
        expectedExitedInstance: RuntimeExitedInstance? = nil,
        stopWitness: RuntimeStopWitness? = nil,
        summary: String,
        desiredService: DesiredRuntimeService? = nil
    ) {
        self.kind = kind
        self.identity = identity
        self.resourceIdentifier = resourceIdentifier
        self.isDestructive = isDestructive
        self.requiresProcessCompletion = requiresProcessCompletion
        self.expectedExitedInstance = expectedExitedInstance
        self.stopWitness = stopWitness
        self.summary = summary
        self.desiredService = desiredService
    }
}
