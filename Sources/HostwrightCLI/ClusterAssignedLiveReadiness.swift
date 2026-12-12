import Foundation
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package actor ClusterAssignedLiveReadiness {
    private struct Key: Hashable {
        let group: String
        let resource: String
        let generation: Int
        let fence: String
    }

    private struct Sample {
        let instance: ClusterNativeReplicaInstance
        let capturedAt: Int64
        let consecutiveSuccesses: Int
    }

    private let store: SQLiteStateStore
    private let nowMilliseconds: @Sendable () -> Int64
    private let execute: @Sendable (LifecycleResourceBinding, ClusterAssignedReadinessProbeContext, RuntimeProbeExecutionRequest) async -> RuntimeProbeAttemptResult
    private var samples: [Key: Sample] = [:]
    private var inFlight = Set<Key>()

    package init(store: SQLiteStateStore) {
        self.init(store: store, nowMilliseconds: { Int64(Date().timeIntervalSince1970 * 1_000) }) { binding, context, request in
            #if HOSTWRIGHT_TEST_RUNTIME
            if let recording = context.runtime as? any RecordingReadinessProviding, request.action.kind == .exec {
                return await RecordingReadinessExecutor(runtime: recording, binding: binding, desired: context.desired)
                    .executeProbe(request)
            }
            #endif
            if let helper = context.runtime as? AppleContainerizationRuntimeAdapter,
               ContainerizationHelperExecProbeRequest.isSupported(by: context.capability),
               let instance = UUID(uuidString: context.native.runtimeID) {
                return await ContainerizationLifecycleProbeExecutor(adapter: helper, capability: context.capability,
                    target: .init(resourceIdentifier: binding.resourceIdentifier, runtimeInstanceUUID: instance,
                                  expectedOwnership: binding.ownershipEvidence), desired: context.desired,
                    nowMilliseconds: { Int64(Date().timeIntervalSince1970 * 1_000) }).executeProbe(request)
            }
            return await LifecycleProbeExecutor(binding: binding, desiredService: context.desired, capabilitySnapshot: context.capability)
                .executeProbe(request)
        }
    }

    init(
        store: SQLiteStateStore, nowMilliseconds: @escaping @Sendable () -> Int64,
        execute: @escaping @Sendable (LifecycleResourceBinding, ClusterAssignedReadinessProbeContext, RuntimeProbeExecutionRequest) async -> RuntimeProbeAttemptResult
    ) {
        self.store = store
        self.nowMilliseconds = nowMilliseconds
        self.execute = execute
    }

    package func sample(_ context: ClusterAssignedReadinessProbeContext) async throws -> Bool {
        let key = Key(group: context.groupID, resource: context.owner.resourceUUID,
                      generation: context.owner.resourceGeneration, fence: context.owner.fencingToken)
        let probes = context.desired.probes
        let kind: RuntimeProbeKind = probes.readiness == nil ? .startup : .readiness
        let binding = try LifecycleResourceBinding(
            record: context.owner, identity: context.desired.identity, providerID: context.capability.descriptor.providerID
        )
        guard context.native.lifecycle == .running, context.native.ownership == binding.ownershipEvidence,
              context.native.name == binding.resourceIdentifier || context.native.runtimeID == binding.resourceIdentifier,
              let instance = ClusterNativeReplicaInstance(context.native),
              let probe = probes[kind], Self.ownsEndpoint(probe.action, context: context) else {
            samples.removeValue(forKey: key)
            return false
        }
        try RuntimeProbeValidator.validate(probe, declaredContainerPorts: Set(context.desired.ports.map(\.containerPort)))
        let started = nowMilliseconds()
        // Exact rollout promotion already requires the startup gate and start period.
        if !context.promoted && (probes.startup != nil || probe.startPeriodSeconds > 0) {
            let nativeUUID = context.capability.descriptor.providerID == .appleContainerization ? UUID(uuidString: context.native.runtimeID) : nil
            let saved = try LifecycleProbeCheckpointStore(store: store).loadLatest(groupID: context.groupID,
                resourceIdentifier: binding.resourceIdentifier, nativeInstanceUUID: nativeUUID)
            if probes.startup != nil, saved?.state(for: .startup)?.phase != .succeeded { return false }
            if probe.startPeriodSeconds > 0 {
                guard let launched = saved?.startedAtMilliseconds, launched <= started,
                      started - launched >= Int64(probe.startPeriodSeconds) * 1_000 else { return false }
            }
        }

        let interval = Int64(probe.intervalSeconds) * 1_000
        let previous = samples[key].flatMap { $0.instance == instance ? $0 : nil }
        let needsSpacing = context.capability.descriptor.providerID != .appleContainerization || probe.successThreshold > 1
        if needsSpacing, let previous, started < previous.capturedAt + interval { return false }
        guard inFlight.insert(key).inserted else { return false }
        defer { inFlight.remove(key) }
        let result = await execute(binding, context, .init(
            resourceIdentifier: binding.resourceIdentifier, kind: kind, attempt: 1,
            action: probe.action, timeoutSeconds: probe.timeoutSeconds
        ))
        try Task.checkCancellation()
        let consecutive = if let previous, started - previous.capturedAt <= 2 * interval {
            previous.consecutiveSuccesses
        } else {
            0
        }
        let successes = result.outcome == .succeeded ? min(consecutive + 1, probe.successThreshold) : 0
        if samples.count >= 2_048, samples[key] == nil,
           let oldest = samples.min(by: { $0.value.capturedAt < $1.value.capturedAt }) {
            samples.removeValue(forKey: oldest.key)
        }
        samples[key] = Sample(instance: instance, capturedAt: nowMilliseconds(), consecutiveSuccesses: successes)
        return successes >= probe.successThreshold
    }

    private static func ownsEndpoint(_ action: RuntimeProbeAction, context: ClusterAssignedReadinessProbeContext) -> Bool {
        let port: Int
        switch action {
        case .exec: return true
        case .http(let action): port = action.port
        case .tcp(let action): port = action.port
        }
        let candidates = context.desired.ports.filter {
            $0.containerPort == port && $0.protocolName == .tcp && $0.hostPort != nil &&
                $0.bindAddress.map(LifecycleProbeLoopbackOrigin.isLoopback) == true
        }
        guard candidates.count == 1, let mapping = candidates.first, let host = mapping.bindAddress else { return false }
        return context.native.ports.contains {
            $0.containerPort == port && $0.protocolName == .tcp && $0.hostPort == mapping.hostPort &&
                $0.hostAddress.map(LifecycleProbeLoopbackOrigin.canonicalHost) == LifecycleProbeLoopbackOrigin.canonicalHost(host)
        }
    }
}
