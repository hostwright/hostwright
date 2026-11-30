import HostwrightRuntime
import HostwrightState

public enum MultiServiceReconciliationMode: String, Equatable, Sendable {
    case up
    case down
    case remove
}

public enum MultiServiceReconciliationError: Error, Equatable, Sendable {
    case invalidParallelism(Int)
    case projectMismatch(expected: String, actual: String)
    case duplicateDesiredIdentity(String)
    case invalidReplicaSet(String)
    case inconsistentReplicaDependencies(String)
    case clusterPlacementScopeMismatch
    case remoteDependenciesRequireClusterExecution([ClusterRemoteDependencyGate])
    case duplicateDependency(service: String, dependency: String)
    case missingDependency(service: String, dependency: String)
    case dependencyCycle([String])
    case duplicateObservedIdentity(String)
    case duplicateObservedResourceIdentifier(String)
    case unmanagedResourceCollision(String)
    case ownershipRequired(String)
    case desiredSpecificationDriftRequiresUpdate([String])
    case unsafeObservedState(identity: String, state: RuntimeLifecycleState)
    case unsatisfiedDependency(service: String, dependency: String, condition: RuntimeDependencyCondition)
    case duplicatePlanNode(String)
    case invalidPlanDependency(node: String, dependency: String)
    case internalPlanCycle([String])
}

public struct MultiServiceLifecycleNodeDraft: Equatable, Sendable {
    public let key: String
    public let action: LifecyclePlanAction
    public let identity: RuntimeServiceIdentity
    public let resourceIdentifier: String
    public let desiredService: DesiredRuntimeService?
    public let dependencies: [String]
    public let preconditions: [LifecyclePlanCondition]
    public let postconditions: [LifecyclePlanCondition]
    public let requiresReobservationAfter: Bool
    public let clusterPlacement: ClusterOwnershipPlacement?

    public init(
        key: String,
        action: LifecyclePlanAction,
        identity: RuntimeServiceIdentity,
        resourceIdentifier: String,
        desiredService: DesiredRuntimeService?,
        dependencies: [String] = [],
        preconditions: [LifecyclePlanCondition] = [],
        postconditions: [LifecyclePlanCondition] = [],
        requiresReobservationAfter: Bool = true,
        clusterPlacement: ClusterOwnershipPlacement? = nil
    ) {
        self.key = key
        self.action = action
        self.identity = identity
        self.resourceIdentifier = resourceIdentifier
        self.desiredService = desiredService
        self.dependencies = dependencies.sorted()
        self.preconditions = preconditions.sorted { $0.orderingKey < $1.orderingKey }
        self.postconditions = postconditions.sorted { $0.orderingKey < $1.orderingKey }
        self.requiresReobservationAfter = requiresReobservationAfter
        self.clusterPlacement = clusterPlacement
    }
}

public struct MultiServiceReconciliationWave: Equatable, Sendable {
    public let index: Int
    public let nodes: [MultiServiceLifecycleNodeDraft]
    public let requiresReobservationAfter: Bool

    public init(index: Int, nodes: [MultiServiceLifecycleNodeDraft]) {
        self.index = index
        self.nodes = nodes.sorted { $0.key < $1.key }
        self.requiresReobservationAfter = !nodes.isEmpty
    }
}

public struct MultiServiceReconciliationPlan: Equatable, Sendable {
    public let mode: MultiServiceReconciliationMode
    public let waves: [MultiServiceReconciliationWave]
    public let untouchedObservedResourceIdentifiers: [String]

    public init(
        mode: MultiServiceReconciliationMode,
        waves: [MultiServiceReconciliationWave],
        untouchedObservedResourceIdentifiers: [String]
    ) {
        self.mode = mode
        self.waves = waves
        self.untouchedObservedResourceIdentifiers = untouchedObservedResourceIdentifiers.sorted()
    }

    public var nodes: [MultiServiceLifecycleNodeDraft] {
        waves.flatMap(\.nodes)
    }

    public var mutatesRuntime: Bool {
        nodes.contains { $0.action.mutatesRuntime }
    }
}
