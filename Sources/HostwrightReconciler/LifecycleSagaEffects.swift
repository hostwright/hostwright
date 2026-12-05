import HostwrightRuntime
import HostwrightState

public struct LifecycleSagaContext: Sendable {
    public let plan: LifecyclePlan
    public let operationID: String
    public let groupID: String
    public let fencingToken: String
    public let leaseOwner: String?
    public let attempt: Int
    public let direction: OperationGroupStepDirection

    public init(
        plan: LifecyclePlan,
        operationID: String,
        groupID: String,
        fencingToken: String,
        leaseOwner: String? = nil,
        attempt: Int,
        direction: OperationGroupStepDirection = .forward
    ) {
        self.plan = plan
        self.operationID = operationID
        self.groupID = groupID
        self.fencingToken = fencingToken
        self.leaseOwner = leaseOwner
        self.attempt = attempt
        self.direction = direction
    }
}

public struct LifecycleSagaValidation: Equatable, Sendable {
    public let providerID: RuntimeProviderID
    public let providerGeneration: Int
    public let capabilitySHA256: String
    public let projectResourceUUID: String
    public let projectGeneration: Int
    public let fencingToken: String
    public let ownershipVerified: Bool

    public init(
        providerID: RuntimeProviderID,
        providerGeneration: Int,
        capabilitySHA256: String,
        projectResourceUUID: String,
        projectGeneration: Int,
        fencingToken: String,
        ownershipVerified: Bool
    ) {
        self.providerID = providerID
        self.providerGeneration = providerGeneration
        self.capabilitySHA256 = capabilitySHA256
        self.projectResourceUUID = projectResourceUUID
        self.projectGeneration = projectGeneration
        self.fencingToken = fencingToken
        self.ownershipVerified = ownershipVerified
    }
}

public protocol LifecycleSagaContextValidating: Sendable {
    func validate(
        plan: LifecyclePlan,
        node: LifecyclePlanNode,
        expectedFencingToken: String
    ) async -> LifecycleSagaValidation
}

public struct LifecycleNodeVerification: Codable, Equatable, Sendable {
    public let observationSHA256: String?
    public let summaryRedacted: String

    public init(observationSHA256: String? = nil, summaryRedacted: String) {
        self.observationSHA256 = observationSHA256
        self.summaryRedacted = summaryRedacted
    }
}

public enum LifecycleSagaApplyOutcome: Equatable, Sendable {
    case accepted
    case failed(RuntimeNormalizedFailure)
}

public enum LifecycleSagaObservation: Equatable, Sendable {
    case satisfied(LifecycleNodeVerification)
    case noEffect(LifecycleNodeVerification)
    case effectPresent(LifecycleNodeVerification)
    case ambiguous(LifecycleNodeVerification)
}

public enum LifecycleSagaCompensationOutcome: Equatable, Sendable {
    case compensated(LifecycleNodeVerification)
    case failed(RuntimeNormalizedFailure)
}

public protocol LifecycleSagaEffects: Sendable {
    func apply(
        node: LifecyclePlanNode,
        context: LifecycleSagaContext
    ) async -> LifecycleSagaApplyOutcome

    func observe(
        node: LifecyclePlanNode,
        context: LifecycleSagaContext
    ) async -> LifecycleSagaObservation

    func compensate(
        compensation: LifecycleCompensation,
        node: LifecyclePlanNode,
        context: LifecycleSagaContext
    ) async -> LifecycleSagaCompensationOutcome
}

public enum LifecycleSagaCompensationVerification: Equatable, Sendable {
    case verified(LifecycleNodeVerification)
    case safeHold(reasonCode: String, hintRedacted: String)
}

public protocol LifecycleSagaCompensationVerifying: Sendable {
    func verifyCompensation(
        plan: LifecyclePlan,
        context: LifecycleSagaContext
    ) async -> LifecycleSagaCompensationVerification
}

public protocol LifecycleSagaFinalizing: Sendable {
    func finalize(
        context: LifecycleSagaContext
    ) async throws
}
