import Foundation
import HostwrightCore

public struct AppleContainerizationRuntimeAdapter: RuntimeAdapter {
    private let client: ContainerizationHelperClient
    private let redactionPolicy: RuntimeRedactionPolicy

    public init(
        client: ContainerizationHelperClient,
        redactionPolicy: RuntimeRedactionPolicy = .default
    ) {
        self.client = client
        self.redactionPolicy = redactionPolicy
    }

    public func metadata() async -> RuntimeAdapterMetadata {
        let snapshot = try? await client.negotiate()
        let version = snapshot?.descriptor.components.first(where: {
            $0.identifier == .appleContainerizationHelper
        })?.version
        #if HOSTWRIGHT_TEST_RUNTIME
        if snapshot?.descriptor.components.contains(where: {
            $0.identifier == .appleContainerizationHelper && $0.build == "recording-rollout-v1"
        }) == true {
            return RuntimeAdapterMetadata(
                providerID: .appleContainerization, adapterName: "RecordingRolloutHelper", adapterVersion: HostwrightIdentity.version,
                runtimeName: "hostwright-test-recording-v1", runtimeVersion: version,
                supportsMutation: true, capabilities: [.readOnlyObservation, .lifecycleMutation, .cleanup]
            )
        }
        #endif
        return RuntimeAdapterMetadata(
            providerID: .appleContainerization,
            adapterName: "AppleContainerizationRuntimeAdapter",
            adapterVersion: HostwrightIdentity.version,
            runtimeName: "Apple Containerization",
            runtimeVersion: version,
            supportsMutation: true,
            capabilities: [.readOnlyObservation, .lifecycleMutation, .logStreaming, .cleanup]
        )
    }

    public func capabilities() async throws -> [RuntimeCapability] {
        let snapshot = try await client.negotiate()
        let usable = Set(snapshot.features.filter {
            $0.state == .available || $0.state == .experimental
        }.map(\.feature))
        var result: [RuntimeCapability] = []
        if usable.contains(.observation) { result.append(.readOnlyObservation) }
        if usable.contains(.lifecycle) { result.append(.lifecycleMutation) }
        if usable.contains(.streaming) { result.append(.logStreaming) }
        if usable.contains(.cleanup) { result.append(.cleanup) }
        return result
    }

    public func capabilitySnapshot() async throws -> RuntimeCapabilitySnapshot {
        try await translate { try await client.negotiate() }
    }

    public func inventory() async throws -> RuntimeInventory {
        try await translate { try await client.observe() }
    }

    package func inventory(expectedCapabilitySHA256: String) async throws -> RuntimeInventory {
        try await translate { try await client.observe(expectedCapabilitySHA256: expectedCapabilitySHA256) }
    }

    package func probeExec(_ probe: ContainerizationHelperExecProbeRequest, expectedCapabilitySHA256: String) async throws -> Int32 {
        try await translate { try await client.probeExec(probe, expectedCapabilitySHA256: expectedCapabilitySHA256) }
    }

    package func passiveInventory(expectedCapabilitySHA256: String) async throws -> RuntimeInventory {
        try await translate { try await client.observePassive(expectedCapabilitySHA256: expectedCapabilitySHA256) }
    }

    package func observeAfterRunCreateDeadline(
        _ payload: ContainerizationHelperRunCreateObservation, expectedCapabilitySHA256: String
    ) async throws -> RuntimeInventory {
        try await translate { try await client.observeAfterRunCreateDeadline(payload, expectedCapabilitySHA256: expectedCapabilitySHA256) }
    }

    public func observe(desiredState: DesiredRuntimeState) async throws -> ObservedRuntimeState {
        try await observe(desiredState: desiredState, fromAuthoritativeInventory: inventory())
    }

    package func observe(
        desiredState: DesiredRuntimeState, fromAuthoritativeInventory inventory: RuntimeInventory
    ) async throws -> ObservedRuntimeState {
        guard inventory.authority == .appleContainerizationRuntimeList else { throw RuntimeInventoryError.invalidAuthority }
        let snapshot = try await capabilitySnapshot()
        return ObservedRuntimeState(
            projectName: desiredState.projectName,
            services: try observedServices(inventory, desiredState: desiredState),
            adapterMetadata: await metadata(),
            capabilitySHA256: snapshot.canonicalSHA256
        )
    }

    public func plan(
        desiredState: DesiredRuntimeState,
        observedState: ObservedRuntimeState
    ) async throws -> RuntimePlan {
        RuntimePlan(
            actions: desiredState.services
                .filter { desired in !observedState.services.contains { $0.identity == desired.identity } }
                .sorted { $0.identity.displayName < $1.identity.displayName }
                .map { desired in
                    PlannedRuntimeAction(
                        kind: .create,
                        identity: desired.identity,
                        resourceIdentifier: desired.identity.managedResourceIdentifier,
                        isDestructive: false,
                        summary: "Create missing service \(desired.identity.displayName).",
                        desiredService: desired
                    )
                },
            capabilitySHA256: observedState.capabilitySHA256
        )
    }

    public func logs(for service: ObservedRuntimeService, tail: Int) async throws -> RuntimeLogResult {
        let text = try await translate { try await client.logs(service.resourceIdentifier, lineLimit: tail) }
        return RuntimeLogResult(identity: service.identity, text: text, lineLimit: min(max(1, tail), 1_000))
    }

    public func runtimeVersion() async throws -> String {
        let snapshot = try await capabilitySnapshot()
        guard let component = snapshot.descriptor.components.first(where: {
            $0.identifier == .appleContainerizationFramework
        }) else {
            throw RuntimeAdapterError.outputParseFailed("Containerization framework version was unavailable.")
        }
        return component.version
    }

    public func runtimeReadiness() async throws -> RuntimeReadinessReport {
        let snapshot = try await capabilitySnapshot()
        let helper = snapshot.descriptor.components.first(where: {
            $0.identifier == .appleContainerizationHelper
        })
        let framework = snapshot.descriptor.components.first(where: {
            $0.identifier == .appleContainerizationFramework
        })
        return RuntimeReadinessReport(
            runtimeName: "Apple Containerization",
            cliVersion: helper?.version ?? "unknown",
            serviceState: .running,
            serviceVersion: framework?.version,
            serviceBuild: framework?.build
        )
    }

    public func localImageEvidence(for imageReference: String) async throws -> RuntimeLocalImageEvidence {
        try await translate { try await client.localImageEvidence(imageReference) }
    }

    public func resourceUsage(for resourceIdentifier: String) async throws -> RuntimeResourceUsageSnapshot {
        try await translate { try await client.resourceUsage(resourceIdentifier) }
    }

    public func execute(
        _ action: PlannedRuntimeAction,
        confirmation: RuntimeMutationConfirmation?
    ) async throws -> RuntimeEvent {
        try await execute(action, confirmation: confirmation, runDispatchDeadlineMilliseconds: nil)
    }

    package func executeRunCreate(
        _ action: PlannedRuntimeAction, confirmation: RuntimeMutationConfirmation, dispatchDeadlineMilliseconds: Int64
    ) async throws -> RuntimeEvent {
        guard action.kind == .create, confirmation.context?.clusterNodeUUID != nil, dispatchDeadlineMilliseconds > 0 else {
            throw RuntimeAdapterError.commandRejected(classification: .mutating, message: "Run create requires a bounded cluster confirmation.")
        }
        return try await execute(action, confirmation: confirmation, runDispatchDeadlineMilliseconds: dispatchDeadlineMilliseconds)
    }

    private func execute(
        _ action: PlannedRuntimeAction, confirmation: RuntimeMutationConfirmation?, runDispatchDeadlineMilliseconds: Int64?
    ) async throws -> RuntimeEvent {
        guard confirmation?.confirmed == true,
              confirmation?.planHash?.isEmpty == false,
              let context = confirmation?.context,
              context.providerID == .appleContainerization,
              action.expectedExitedInstance == nil || action.kind == .start,
              action.stopWitness == nil || action.kind == .stop,
              context.validationIssue == nil else {
            throw RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message: "Containerization mutation requires a confirmed plan and valid fenced provider context."
            )
        }
        switch action.kind {
        case .create:
            guard let service = action.desiredService,
                  service.identity == action.identity,
                  RuntimeManagedResourceIdentity.isScopedCurrentIdentifier(
                      action.resourceIdentifier,
                      for: service.identity
                  ) else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy(
                    "Containerization create requires the supported local-image lifecycle subset."
                )
            }
            let volumeMounts = try service.mounts.map { mount -> RuntimeInventoryMount in
                guard mount.isManagedVolumeRequest, runDispatchDeadlineMilliseconds == nil else {
                    throw RuntimeAdapterError.mutationUnavailableByPolicy("Containerization requires managed named volumes.")
                }
                return .init(source: mount.source, target: mount.target, kind: .volume,
                             access: mount.access == .readOnly ? .readOnly : .readWrite)
            }
            guard ContainerizationHelperResourceAllocation.isValid(cpuCount: service.cpuCount, memoryBytes: service.memoryBytes) else {
                throw RuntimeAdapterError.commandRejected(classification: .mutating,
                    message: "Containerization requires explicit positive CPU and memory limits within SDK bounds.")
            }
            let allowsNativeExecProbes = service.probes.configuredKinds.isEmpty ? false
                : ContainerizationHelperExecProbeRequest.isSupported(by: try await capabilitySnapshot())
            try RuntimeCreateSubsetPolicy.validate(service, providerID: .appleContainerization, clusterNodeUUID: context.clusterNodeUUID,
                                                   allowsNativeExecProbes: allowsNativeExecProbes)
            let image = try await localImageEvidence(for: service.image)
            if let lock = service.imageLock {
                do {
                    try lock.verify(
                        image,
                        providerID: context.providerID,
                        capabilitySHA256: context.capabilitySHA256, nodeUUID: context.clusterNodeUUID
                    )
                } catch {
                    throw RuntimeAdapterError.commandRejected(
                        classification: .mutating,
                        message:
                            "Containerization local image content no longer " +
                            "matches the confirmed digest lock."
                    )
                }
            }
            let labels = try RuntimeManagedResourceIdentity.labels(
                for: action.identity,
                resourceIdentifier: action.resourceIdentifier,
                context: context
            )
                .map { RuntimeInventoryLabel(key: $0.key, value: $0.value) }
                .sorted { $0.key < $1.key }
            let result = try await translate {
                try await client.create(
                    ContainerizationHelperCreatePayload(
                        resourceIdentifier: action.resourceIdentifier,
                        resourceUUID: context.resourceUUID,
                        projectUUID: context.projectResourceUUID,
                        logicalServiceName: service.logicalServiceName,
                        image: ContainerizationHelperImageEvidence(image),
                        command: service.command,
                        environment: service.environment.map {
                            RuntimeInventoryEnvironmentEntry(name: $0.name, value: $0.value)
                        },
                        labels: labels,
                        volumeMounts: volumeMounts,
                        networks: service.networks,
                        cpuCount: service.cpuCount,
                        memoryBytes: service.memoryBytes,
                        networkPolicy: service.networkPolicy,
                        runDispatchDeadlineMilliseconds: runDispatchDeadlineMilliseconds
                    ),
                    context: context
                )
            }
            return event(action, result: result, verb: "Created")
        case .start:
            guard !action.requiresProcessCompletion else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy(
                    "Containerization completion-aware start is unavailable because the helper cannot prove the init-process exit status."
                )
            }
            let result = try await translate {
                try await client.start(await mutationPayload(action, context: context), context: context)
            }
            return event(action, result: result, verb: "Started")
        case .restart:
            guard action.isDestructive else {
                throw RuntimeAdapterError.commandRejected(
                    classification: .mutating,
                    message: "Managed restart requires an explicitly destructive action."
                )
            }
            let result = try await translate {
                try await client.restart(await mutationPayload(action, context: context), context: context)
            }
            return event(action, result: result, verb: "Restarted")
        case .remove:
            guard action.isDestructive else {
                throw RuntimeAdapterError.commandRejected(
                    classification: .mutating,
                    message: "Delete requires an explicitly destructive action."
                )
            }
            let result = try await translate {
                try await client.delete(await mutationPayload(action, context: context), context: context)
            }
            return event(action, result: result, verb: "Deleted")
        case .stop:
            guard action.isDestructive else {
                throw RuntimeAdapterError.commandRejected(
                    classification: .mutating,
                    message: "Migration quiescence requires an explicitly destructive action."
                )
            }
            let result = try await translate {
                try await client.stop(await mutationPayload(action, context: context), context: context)
            }
            return event(action, result: result, verb: "Stopped")
        case .update, .noOp:
            throw RuntimeAdapterError.mutationUnavailableByPolicy(
                "Runtime action '\(action.kind.rawValue)' is unavailable."
            )
        }
    }

    package func stopExactRunningInstance(
        _ request: ContainerizationHelperInstancePayload, identity: RuntimeServiceIdentity, confirmation: RuntimeMutationConfirmation
    ) async throws -> RuntimeEvent {
        try await mutateExactInstance(.stopExact, request: request, identity: identity, confirmation: confirmation, lifecycle: .stopped)
    }

    package func startExactFreshInstance(
        _ request: ContainerizationHelperInstancePayload, identity: RuntimeServiceIdentity, confirmation: RuntimeMutationConfirmation
    ) async throws -> RuntimeEvent {
        try await mutateExactInstance(.startExact, request: request, identity: identity, confirmation: confirmation, lifecycle: .running)
    }

    package func startExactInstanceToExit(
        _ request: ContainerizationHelperRunPayload, identity: RuntimeServiceIdentity, confirmation: RuntimeMutationConfirmation
    ) async throws -> RuntimeExitedInstance {
        let context = try confirmedExactMutation(request.instance, identity: identity, confirmation: confirmation)
        return try await translate { try await client.startToExit(request, context: context) }
    }

    package func deleteExactInactiveInstance(
        _ request: ContainerizationHelperInstancePayload, identity: RuntimeServiceIdentity, confirmation: RuntimeMutationConfirmation
    ) async throws -> RuntimeEvent {
        try await mutateExactInstance(.deleteExact, request: request, identity: identity, confirmation: confirmation, lifecycle: .missing)
    }

    private func mutateExactInstance(
        _ operation: ContainerizationHelperOperation, request: ContainerizationHelperInstancePayload, identity: RuntimeServiceIdentity,
        confirmation: RuntimeMutationConfirmation, lifecycle: RuntimeInventoryLifecycleState
    ) async throws -> RuntimeEvent {
        let context = try confirmedExactMutation(request, identity: identity, confirmation: confirmation)
        let result = try await translate { try await client.mutateExactInstance(operation, payload: request, context: context, expectedLifecycle: lifecycle) }
        return RuntimeEvent(identity: identity, message: "Verified native instance is \(lifecycle.rawValue).", resourceIdentifier: result.resourceIdentifier)
    }

    private func confirmedExactMutation(
        _ request: ContainerizationHelperInstancePayload, identity: RuntimeServiceIdentity, confirmation: RuntimeMutationConfirmation
    ) throws -> RuntimeMutationContext {
        guard confirmation.confirmed, confirmation.planHash?.isEmpty == false, let context = confirmation.context,
              context.clusterNodeUUID != nil,
              RuntimeManagedResourceIdentity.isScopedCurrentIdentifier(request.resourceIdentifier, for: identity) else {
            throw RuntimeAdapterError.commandRejected(classification: .mutating,
                message: "Exact native instance mutation requires a confirmed plan for the owning cluster worker.")
        }
        return context
    }

    private func observedServices(
        _ inventory: RuntimeInventory,
        desiredState: DesiredRuntimeState
    ) throws -> [ObservedRuntimeService] {
        var hints: [String: RuntimeOwnedResourceHint] = [:]
        for hint in desiredState.ownedResourceHints {
            guard hint.identity.projectName == desiredState.projectName,
                  hints.updateValue(hint, forKey: hint.resourceIdentifier) == nil else {
                throw RuntimeAdapterError.outputParseFailed("Runtime state contained conflicting ownership hints.")
            }
        }
        let networks = Dictionary(uniqueKeysWithValues: inventory.networks.map { ($0.runtimeID, $0) })
        return try inventory.containers.compactMap { container in
            let candidates = hints.values.filter { hint in
                hint.resourceIdentifier == container.name ||
                    hint.resourceIdentifier == container.runtimeID ||
                    (hint.ownership?.resourceUUID != nil &&
                        hint.ownership?.resourceUUID == container.ownership?.resourceUUID) ||
                    container.labels.contains { label in
                        (label.key == RuntimeManagedResourceIdentity.resourceIdentifierLabel &&
                            label.value == hint.resourceIdentifier) ||
                            (label.key == RuntimeManagedResourceIdentity.resourceUUIDLabel &&
                                label.value.lowercased() == hint.ownership?.resourceUUID)
                    }
            }
            guard candidates.count <= 1 else {
                throw RuntimeAdapterError.outputParseFailed("Containerization inventory matched conflicting ownership hints.")
            }
            guard let hint = candidates.first else { return nil }
            guard container.name == hint.resourceIdentifier else {
                throw RuntimeAdapterError.outputParseFailed("Containerization inventory did not match its canonical resource name.")
            }
            let labels = Dictionary(uniqueKeysWithValues: container.labels.map { ($0.key, $0.value) })
            guard hint.identityVersion == RuntimeManagedResourceIdentity.currentVersion,
                  let expected = hint.ownership,
                  expected.providerID == .appleContainerization,
                  ownershipMatchesObservation(container.ownership, hint: hint, expected: expected),
                  RuntimeManagedResourceIdentity.identity(from: labels) == hint.identity,
                  RuntimeManagedResourceIdentity.labelsMatch(
                    labels,
                    identity: hint.identity,
                    resourceIdentifier: hint.resourceIdentifier
                  ) else {
                throw RuntimeAdapterError.outputParseFailed(
                    "Containerization inventory did not match exact UUID-backed ownership."
                )
            }
            return ObservedRuntimeService(
                identity: hint.identity,
                resourceIdentifier: hint.resourceIdentifier,
                image: container.imageReference,
                lifecycleState: lifecycle(container.lifecycle),
                healthState: health(container.health),
                ports: container.ports.map {
                    RuntimePortMapping(
                        hostPort: $0.hostPort,
                        containerPort: $0.containerPort,
                        protocolName: $0.protocolName == .udp ? .udp : .tcp,
                        bindAddress: $0.hostAddress
                    )
                },
                publishedSockets: container.publishedSockets,
                networks: container.networks.map { attachment in
                    let network = networks[attachment.networkID]
                    return RuntimeNetworkAttachment(
                        name: attachment.networkID,
                        kind: network?.kind,
                        address: attachment.addresses.first,
                        gateway: attachment.gateway,
                        interfaceName: attachment.interfaceName,
                        ipv4Address: attachment.addresses.first { $0.contains(".") },
                        ipv4Gateway: attachment.gateway?.contains(".") == true ? attachment.gateway : nil,
                        ipv6Address: attachment.addresses.first { $0.contains(":") },
                        macAddress: attachment.macAddress
                    )
                },
                mounts: container.mounts.map {
                    RuntimeMountReference(
                        source: $0.source,
                        target: $0.target,
                        kind: $0.kind == .volume ? .volume : .bind,
                        access: $0.access == .readOnly ? .readOnly : .readWrite
                    )
                },
                allocation: container.allocation,
                ownership: container.ownership
            )
        }.sorted { ($0.identity.displayName, $0.resourceIdentifier) < ($1.identity.displayName, $1.resourceIdentifier) }
    }

    private func ownershipMatchesObservation(
        _ actual: RuntimeInventoryOwnershipEvidence?,
        hint: RuntimeOwnedResourceHint,
        expected: RuntimeInventoryOwnershipEvidence
    ) -> Bool {
        guard let alternate = hint.authorizedAlternateOwnership else {
            return actual == expected
        }
        guard alternate.resourceUUID == expected.resourceUUID,
              alternate.projectUUID == expected.projectUUID,
              alternate.resourceGeneration == expected.resourceGeneration,
              alternate.projectGeneration == expected.projectGeneration,
              alternate.providerID == expected.providerID,
              alternate.providerGeneration == expected.providerGeneration,
              UUID(uuidString: alternate.fencingToken) != nil,
              alternate.fencingToken != expected.fencingToken else { return false }
        return actual == expected || actual == alternate
    }

    private func lifecycle(_ value: RuntimeInventoryLifecycleState) -> RuntimeLifecycleState {
        switch value {
        case .unknown: .unknown
        case .missing: .missing
        case .created: .created
        case .running: .running
        case .stopped: .stopped
        case .exited: .exited
        case .failed: .failed
        }
    }

    private func health(_ value: RuntimeInventoryHealth) -> RuntimeHealthState {
        switch value.availability {
        case .notConfigured: return .notConfigured
        case .unsupported, .unavailable: return .unknown
        case .available:
            switch value.state {
            case .starting: return .starting
            case .healthy: return .healthy
            case .unhealthy: return .unhealthy
            case .unknown, .none: return .unknown
            }
        }
    }

    private func translate<T>(_ operation: () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch let error as RuntimeAdapterError { throw error.redacted(using: redactionPolicy) }
        catch let error as ContainerizationHelperClientError {
            switch error {
            case .remote(let failure):
                throw RuntimeAdapterError.normalizedFailure(failure)
            case .cancelled:
                throw RuntimeAdapterError.commandCancelled(
                    command: "containerization-helper",
                    partialOutput: "",
                    partialError: "The helper request was cancelled."
                )
            case .timedOut:
                throw RuntimeAdapterError.commandTimedOut(
                    command: "containerization-helper",
                    partialOutput: "",
                    partialError: "The helper request timed out."
                )
            case .responseTooLarge:
                throw RuntimeAdapterError.commandOutputLimitExceeded(
                    command: "containerization-helper",
                    partialOutput: "",
                    partialError: "The helper response exceeded its bound."
                )
            case .peerAuthenticationFailed, .unsafeExecutable, .unsafeConfiguration,
                 .unsafeRuntimeDirectory, .socketUnsafe:
                throw RuntimeAdapterError.permissionDenied("Containerization helper trust validation failed.")
            case .socketUnavailable, .connectionFailed, .helperLaunchFailed, .helperExited:
                throw RuntimeAdapterError.runtimeUnavailable("Containerization helper is unavailable.")
            default:
                throw RuntimeAdapterError.outputParseFailed("Containerization helper returned an invalid response.")
            }
        } catch is CancellationError {
            throw RuntimeAdapterError.commandCancelled(
                command: "containerization-helper",
                partialOutput: "",
                partialError: "The helper request was cancelled."
            )
        }
    }
}
