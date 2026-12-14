import Foundation
import HostwrightCore
import HostwrightNetworking

public struct AppleContainerApplyAdapter: RuntimeAdapter, RoutingInventoryProviding {
    public let executableResolver: RuntimeExecutableResolving
    public let processRunner: RuntimeProcessRunning
    public let redactionPolicy: RuntimeRedactionPolicy
    let readOnlyAdapter: AppleContainerReadOnlyAdapter

    public init(
        executableResolver: RuntimeExecutableResolving = RuntimeExecutableResolver(),
        processRunner: RuntimeProcessRunning = SecureRuntimeProcessRunner(),
        redactionPolicy: RuntimeRedactionPolicy = .default
    ) {
        self.executableResolver = executableResolver
        self.processRunner = processRunner
        self.redactionPolicy = redactionPolicy
        self.readOnlyAdapter = AppleContainerReadOnlyAdapter(
            executableResolver: executableResolver,
            processRunner: processRunner,
            redactionPolicy: redactionPolicy
        )
    }

    public func metadata() async -> RuntimeAdapterMetadata {
        RuntimeAdapterMetadata(
            providerID: .appleContainerCLI,
            adapterName: "AppleContainerApplyAdapter",
            adapterVersion: HostwrightIdentity.version,
            runtimeName: "Apple container CLI",
            runtimeVersion: nil,
            supportsMutation: true,
            capabilities: [
                .readOnlyObservation,
                .lifecycleMutation,
                .logStreaming,
                .networkInspection,
                .networkLifecycle,
                .cleanup
            ]
        )
    }

    public func capabilities() async throws -> [RuntimeCapability] {
        guard let executable = try executableResolver.resolveExecutable(named: AppleContainerCommand.executableName) else {
            throw RuntimeAdapterError.runtimeUnavailable("Apple container CLI was not found on PATH.")
        }
        _ = try await readOnlyAdapter.selectedCodec(executable: executable)

        return [
            .readOnlyObservation,
            .lifecycleMutation,
            .logStreaming,
            .networkInspection,
            .networkLifecycle,
            .cleanup
        ]
    }

    public func capabilitySnapshot() async throws -> RuntimeCapabilitySnapshot {
        try await readOnlyAdapter.capabilitySnapshot()
    }

    public func inventory() async throws -> RuntimeInventory {
        try await readOnlyAdapter.inventory()
    }

    public func observe(desiredState: DesiredRuntimeState) async throws -> ObservedRuntimeState {
        let observed = try await readOnlyAdapter.observe(desiredState: desiredState)
        return ObservedRuntimeState(
            projectName: observed.projectName,
            services: observed.services,
            adapterMetadata: await metadata(),
            capabilitySHA256: observed.capabilitySHA256
        )
    }

    public func plan(desiredState: DesiredRuntimeState, observedState: ObservedRuntimeState) async throws -> RuntimePlan {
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
            warnings: [],
            capabilitySHA256: observedState.capabilitySHA256
        )
    }

    public func logs(for service: ObservedRuntimeService, tail: Int) async throws -> RuntimeLogResult {
        try await readOnlyAdapter.logs(for: service, tail: tail)
    }

    public func runtimeVersion() async throws -> String {
        try await readOnlyAdapter.runtimeVersion()
    }

    public func runtimeReadiness() async throws -> RuntimeReadinessReport {
        try await readOnlyAdapter.runtimeReadiness()
    }

    public func resourceUsage(for resourceIdentifier: String) async throws -> RuntimeResourceUsageSnapshot {
        try await readOnlyAdapter.resourceUsage(for: resourceIdentifier)
    }

    public func localImageEvidence(for imageReference: String) async throws -> RuntimeLocalImageEvidence {
        try await readOnlyAdapter.localImageEvidence(for: imageReference)
    }

    public func execute(_ action: PlannedRuntimeAction, confirmation: RuntimeMutationConfirmation?) async throws -> RuntimeEvent {
        guard confirmation?.confirmed == true, confirmation?.planHash?.isEmpty == false else {
            throw RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message: "Runtime mutation requires explicit plan-hash confirmation."
            )
        }
        guard let context = confirmation?.context, context.validationIssue == nil else {
            throw RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message: "Runtime mutation requires a valid Runtime Provider API v2 identity, generation, and fencing context."
            )
        }
        guard context.providerID == .appleContainerCLI, action.expectedExitedInstance == nil, action.stopWitness == nil else {
            throw RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message: "Apple container CLI mutation requires the apple-container-cli provider binding."
            )
        }

        try validateActionPreflight(action)

        guard let executable = try executableResolver.resolveExecutable(named: AppleContainerCommand.executableName) else {
            throw RuntimeAdapterError.runtimeUnavailable("Apple container CLI was not found on PATH.")
        }
        let codec = try await readOnlyAdapter.selectedCodec(executable: executable)

        switch action.kind {
        case .create:
            return try await executeCreate(
                action,
                context: context,
                codec: codec,
                executable: executable
            )
        case .start:
            return try await executeStart(
                action,
                context: context,
                codec: codec,
                executable: executable
            )
        case .restart:
            return try await executeRestart(
                action,
                context: context,
                codec: codec,
                executable: executable
            )
        case .stop:
            return try await executeStop(
                action,
                context: context,
                codec: codec,
                executable: executable
            )
        case .remove:
            return try await executeDelete(
                action,
                context: context,
                codec: codec,
                executable: executable
            )
        case .update, .noOp:
            throw RuntimeAdapterError.mutationUnavailableByPolicy("Runtime action '\(action.kind.rawValue)' is not available.")
        }
    }

    private func executeStop(
        _ action: PlannedRuntimeAction,
        context: RuntimeMutationContext,
        codec: AppleContainerCLICodec,
        executable: ResolvedRuntimeExecutable
    ) async throws -> RuntimeEvent {
        guard action.isDestructive else {
            throw RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message: "Migration quiescence requires an explicitly destructive planned stop."
            )
        }
        let containerID = action.resourceIdentifier
        guard RuntimeManagedResourceIdentity.isSupportedIdentifier(containerID) else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy(
                "Migration quiescence requires an exact supported Hostwright resource identifier."
            )
        }
        let spec = AppleContainerCommand.spec(
            kind: .stopForManagedRestart(containerID: containerID),
            codec: codec,
            executable: executable
        )
        try RuntimeCommandPolicy.validateRestartManagedServiceMutation(spec)
        let result = try await runRedacted(spec)
        try codec.discardMutationOutput(result.standardOutput)
        try await verifyMutation(
            action,
            expected: .stopped,
            context: context,
            codec: codec,
            executable: executable
        )
        return RuntimeEvent(
            identity: action.identity,
            severity: .info,
            message: "Quiesced and verified managed service \(action.identity.displayName) for provider migration.",
            resourceIdentifier: containerID
        )
    }

    private func executeCreate(
        _ action: PlannedRuntimeAction,
        context: RuntimeMutationContext,
        codec: AppleContainerCLICodec,
        executable: ResolvedRuntimeExecutable
    ) async throws -> RuntimeEvent {
        guard let desiredService = action.desiredService else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy("Create-missing-service requires desired runtime service details.")
        }
        guard action.identity == desiredService.identity,
              RuntimeManagedResourceIdentity.isScopedCurrentIdentifier(
                  action.resourceIdentifier,
                  for: desiredService.identity
              ) else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy(
                "Create-missing-service requires an action identity and scoped versioned identifier bound to the desired service."
            )
        }
        try RuntimeCreateSubsetPolicy.validate(desiredService, providerID: .appleContainerCLI, clusterNodeUUID: context.clusterNodeUUID)
        let bindMountLeases = try openBindMountLeases(for: desiredService)

        let imageListSpec = AppleContainerCommand.spec(
            kind: .listImages,
            codec: codec,
            executable: executable
        )
        let imageListResult = try await processRunner.run(imageListSpec)
        if let lock = desiredService.imageLock {
            let evidence = try codec.decodeLocalImageEvidence(
                imageListResult.standardOutput,
                expectedReference: lock.resolvedReference,
                preferredArchitecture: lock.architecture,
                redactionPolicy: redactionPolicy
            )
            do {
                try lock.verify(
                    evidence,
                    providerID: context.providerID,
                    capabilitySHA256: context.capabilitySHA256, nodeUUID: context.clusterNodeUUID
                )
            } catch {
                throw RuntimeAdapterError.commandRejected(
                    classification: .mutating,
                    message:
                        "Local image content no longer matches the confirmed " +
                        "descriptor and platform-variant lock."
                )
            }
        } else {
            guard try codec.containsLocalImage(
                desiredService.image,
                in: imageListResult.standardOutput,
                redactionPolicy: redactionPolicy
            ) else {
                throw RuntimeAdapterError.capabilityUnavailable(
                    .lifecycleMutation
                )
            }
        }

        let projectDNS = try await projectDNSResolution(
            for: desiredService,
            context: context
        )
        let createSpec = try AppleContainerCommand.spec(
            kind: .createContainer,
            codec: codec,
            executable: executable,
            desiredService: desiredService,
            mutationContext: context,
            resourceIdentifier: action.resourceIdentifier,
            dnsServers: projectDNS.servers,
            dnsSearchDomains: projectDNS.searchDomains
        )
        try RuntimeCommandPolicy.validateCreateMissingServiceMutation(createSpec)
        try revalidateBindMountLeases(bindMountLeases)
        if !desiredService.publishedSockets.isEmpty {
            guard try await exactOwnedService(
                action,
                context: context
            ) == nil else {
                throw RuntimeAdapterError.commandRejected(
                    classification: .mutating,
                    message:
                        "Unix socket create requires structured proof that the exact managed container is absent."
                )
            }
        }
        let socketLeases = try RuntimeUnixSocketPublicationSecurity
            .prepareForCreate(
                desiredService.publishedSockets,
                context: context,
                resourceIdentifier: action.resourceIdentifier
            )
        let observedService: ObservedRuntimeService?
        do {
            let result = try await runRedacted(createSpec, activating: true)
            try codec.discardMutationOutput(result.standardOutput)
            observedService = try await verifyMutation(
                action,
                expected: .present,
                context: context,
                codec: codec,
                executable: executable
            )
            try revalidateBindMountLeases(bindMountLeases)
            try verifyBindMountPostcondition(
                desired: desiredService.mounts,
                observed: observedService?.mounts ?? []
            )
            try RuntimeUnixSocketPublicationSecurity.verifyCreated(
                socketLeases,
                requireSocket: false
            )
            try verifyUnixSocketPostcondition(
                desired: desiredService.publishedSockets,
                observed: observedService?.publishedSockets ?? []
            )
        } catch let operationError {
            guard !socketLeases.isEmpty else {
                throw operationError
            }
            let createIsProvenAbsent: Bool
            do {
                createIsProvenAbsent = try await exactOwnedService(
                    action,
                    context: context
                ) == nil
            } catch {
                createIsProvenAbsent = false
            }
            if createIsProvenAbsent {
                try RuntimeUnixSocketPublicationSecurity.cleanupNoEffect(
                    socketLeases
                )
            }
            throw operationError
        }
        let resourceIdentifier = AppleContainerCommand.containerName(
            for: desiredService.identity
        )

        return RuntimeEvent(
            identity: desiredService.identity,
            severity: .info,
            message: "Created and verified missing service \(desiredService.identity.displayName).",
            resourceIdentifier: resourceIdentifier
        )
    }

    private func projectDNSResolution(
        for service: DesiredRuntimeService,
        context: RuntimeMutationContext
    ) async throws -> (
        servers: [String],
        searchDomains: [String]
    ) {
        let requirement: RuntimeProjectDNSRequirement?
        do {
            requirement = try RuntimeProjectDNSContract.requirement(
                from: service.labels,
                projectUUID: context.projectResourceUUID
            )
        } catch {
            throw RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message:
                    "Project DNS binding is incomplete or conflicts with the exact project identity."
            )
        }
        guard let requirement,
              !RuntimeProjectDNSContract.isInfrastructure(
                service.labels
              ) else {
            return ([], [])
        }

        let inventory = try await readOnlyAdapter.inventory()
        let matches = inventory.containers.filter { container in
            guard let ownership = container.ownership,
                  ownership.resourceUUID ==
                    requirement.resourceUUID,
                  ownership.projectUUID ==
                    requirement.projectUUID,
                  ownership.projectGeneration ==
                    context.projectGeneration,
                  ownership.providerID == context.providerID,
                  ownership.providerGeneration ==
                    context.providerGeneration,
                  container.lifecycle == .running,
                  container.imageReference ==
                    CoreDNSInfrastructureImage
                        .immutableLinuxARM64Reference else {
                return false
            }
            let labels = Dictionary(
                uniqueKeysWithValues: container.labels.map {
                    ($0.key, $0.value)
                }
            )
            return RuntimeProjectDNSContract
                .isInfrastructure(labels) &&
                labels[
                    RuntimeProjectDNSContract.resourceUUIDLabel
                ] == requirement.resourceUUID &&
                labels[RuntimeProjectDNSContract.zoneLabel] ==
                    requirement.zone
        }
        guard matches.count == 1,
              let infrastructure = matches.first else {
            throw RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message:
                    "Project DNS requires one exact running UUID-owned CoreDNS instance before workload creation."
            )
        }
        let desiredNetworks = Set(
            service.networks.map(\.networkRuntimeIdentifier)
        )
        let servers = Array(
            Set(
                infrastructure.networks
                    .filter {
                        desiredNetworks.contains($0.networkID)
                    }
                    .flatMap(\.addresses)
                    .compactMap(Self.addressWithoutPrefix)
            )
        ).sorted()
        guard !servers.isEmpty else {
            throw RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message:
                    "Project DNS has no observed address on a network shared with the workload."
            )
        }
        return (servers, [requirement.zone])
    }

    private static func addressWithoutPrefix(
        _ value: String
    ) -> String? {
        let address = value.split(
            separator: "/",
            maxSplits: 1,
            omittingEmptySubsequences: false
        ).first.map(String.init) ?? value
        guard !address.isEmpty,
              !address.contains("%") else {
            return nil
        }
        return address
    }

    private func executeStart(
        _ action: PlannedRuntimeAction,
        context: RuntimeMutationContext,
        codec: AppleContainerCLICodec,
        executable: ResolvedRuntimeExecutable
    ) async throws -> RuntimeEvent {
        let containerID = action.resourceIdentifier
        guard RuntimeManagedResourceIdentity.isSupportedIdentifier(containerID) else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy("Start-managed-service requires an exact supported Hostwright resource identifier.")
        }
        let spec = AppleContainerCommand.spec(
            kind: .startContainer(
                containerID: containerID,
                attach: action.requiresProcessCompletion
            ),
            codec: codec,
            executable: executable
        )
        try RuntimeCommandPolicy.validateStartManagedServiceMutation(spec)
        let publishedSockets =
            action.desiredService?.publishedSockets ?? []
        if !publishedSockets.isEmpty {
            guard let service = try await exactOwnedService(
                action,
                context: context
            ), [.created, .stopped, .exited].contains(
                service.lifecycleState
            ) else {
                throw RuntimeAdapterError.commandRejected(
                    classification: .mutating,
                    message:
                        "Unix socket activation requires structured proof that the exact managed container is stopped."
                )
            }
            try RuntimeUnixSocketPublicationSecurity
                .prepareForActivation(
                    publishedSockets,
                    context: context,
                    resourceIdentifier: containerID
                )
        }
        let result = try await runRedacted(spec, activating: true)
        try codec.discardMutationOutput(result.standardOutput)
        let observedService = try await verifyMutation(
            action,
            expected: action.requiresProcessCompletion ? .exited : .running,
            context: context,
            codec: codec,
            executable: executable
        )
        if let observedService {
            try RuntimeUnixSocketPublicationSecurity.verifyExisting(
                action.desiredService?.publishedSockets ??
                    observedService.publishedSockets,
                context: context,
                resourceIdentifier: containerID
            )
        }
        return RuntimeEvent(
            identity: action.identity,
            severity: .info,
            message: "Started and verified managed service \(action.identity.displayName).",
            resourceIdentifier: containerID
        )
    }

    private func executeRestart(
        _ action: PlannedRuntimeAction,
        context: RuntimeMutationContext,
        codec: AppleContainerCLICodec,
        executable: ResolvedRuntimeExecutable
    ) async throws -> RuntimeEvent {
        guard action.isDestructive else {
            throw RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message: "Restart-managed-service requires an explicitly destructive planned action."
            )
        }

        let containerID = action.resourceIdentifier
        guard RuntimeManagedResourceIdentity.isSupportedIdentifier(containerID) else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy("Restart-managed-service requires an exact supported Hostwright resource identifier.")
        }
        let initialLifecycle = try await exactOwnedLifecycle(
            action,
            context: context
        )
        try RuntimeActivationAuthority.validate()
        let stoppedByRestart: Bool
        switch initialLifecycle {
        case .running:
            let stopSpec = AppleContainerCommand.spec(
                kind: .stopForManagedRestart(containerID: containerID),
                codec: codec,
                executable: executable
            )
            try RuntimeCommandPolicy.validateRestartManagedServiceMutation(stopSpec)
            let stopResult = try await runRedacted(stopSpec)
            try codec.discardMutationOutput(stopResult.standardOutput)
            try await verifyMutation(
                action,
                expected: .stopped,
                context: context,
                codec: codec,
                executable: executable
            )
            stoppedByRestart = true
        case .created, .stopped, .exited:
            stoppedByRestart = false
        case .missing, .none:
            throw RuntimeAdapterError.outputParseFailed(
                "Structured pre-restart observation did not find the exact owned resource."
            )
        case .failed, .unknown:
            throw RuntimeAdapterError.outputParseFailed(
                "Structured pre-restart observation returned an ambiguous lifecycle state."
            )
        }

        let startSpec = AppleContainerCommand.spec(
            kind: .startForManagedRestart(containerID: containerID),
            codec: codec,
            executable: executable
        )
        let startResult: RuntimeCommandResult
        do {
            try RuntimeCommandPolicy.validateRestartManagedServiceMutation(startSpec)
            try RuntimeUnixSocketPublicationSecurity
                .prepareForActivation(
                    action.desiredService?.publishedSockets ?? [],
                    context: context,
                    resourceIdentifier: containerID
                )
            startResult = try await runRedacted(startSpec, activating: true)
            try codec.discardMutationOutput(startResult.standardOutput)
            let observedService = try await verifyMutation(
                action,
                expected: .running,
                context: context,
                codec: codec,
                executable: executable
            )
            if let observedService {
                try RuntimeUnixSocketPublicationSecurity.verifyExisting(
                    action.desiredService?.publishedSockets ??
                        observedService.publishedSockets,
                    context: context,
                    resourceIdentifier: containerID
                )
            }
        } catch {
            if stoppedByRestart {
                throw managedRestartStartFailedAfterStop(error)
            }
            throw error
        }

        return RuntimeEvent(
            identity: action.identity,
            severity: .info,
            message: "Restarted and verified managed service \(action.identity.displayName).",
            resourceIdentifier: containerID
        )
    }

    private func managedRestartStartFailedAfterStop(_ error: Error) -> RuntimeAdapterError {
        let redacted = redactionPolicy.redact(String(describing: error))
        if let runtimeError = error as? RuntimeAdapterError {
            switch runtimeError.redacted(using: redactionPolicy) {
            case .commandFailed(_, let message, let standardError):
                return .managedRestartStartFailedAfterStop(message: message, standardError: standardError)
            case .commandTimedOut(let command, let partialOutput, let partialError):
                return .managedRestartStartFailedAfterStop(
                    message: "Managed restart start timed out after stop succeeded: \(command) \(partialOutput)",
                    standardError: partialError
                )
            default:
                return .managedRestartStartFailedAfterStop(message: redactionPolicy.redact(String(describing: runtimeError)), standardError: "")
            }
        }
        return .managedRestartStartFailedAfterStop(message: redacted, standardError: "")
    }

    private func openBindMountLeases(for desiredService: DesiredRuntimeService) throws -> [GuardedMountLease] {
        try desiredService.mounts.compactMap { mount in
            guard mount.kind == .bind else {
                return nil
            }
            guard mount.mode == nil, mount.sizeBytes == nil else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy(
                    "Apple container CLI bind mounts do not support mode or size options."
                )
            }
            return try GuardedMountSecurity.openBindSource(mount.source)
        }
    }

    private func revalidateBindMountLeases(_ leases: [GuardedMountLease]) throws {
        for lease in leases {
            try GuardedMountSecurity.revalidate(lease)
        }
    }

    private func verifyBindMountPostcondition(
        desired: [RuntimeMountReference],
        observed: [RuntimeMountReference]
    ) throws {
        let desiredBindMounts = desired
            .filter { $0.kind == .bind }
            .sorted(by: stableMountOrdering)
        guard !desiredBindMounts.isEmpty else {
            return
        }

        let observedByTarget = Dictionary(grouping: observed, by: \.target)
        for mount in desiredBindMounts {
            guard let candidates = observedByTarget[mount.target],
                  candidates.count == 1,
                  candidates[0] == mount else {
                throw RuntimeAdapterError.outputParseFailed(
                    "Structured post-create observation did not preserve the exact guarded bind-mount source, target, kind, access, mode, and size."
                )
            }
        }
    }

    private func verifyUnixSocketPostcondition(
        desired: [RuntimeUnixSocketPublication],
        observed: [RuntimeUnixSocketPublication]
    ) throws {
        let desiredSet = Set(desired)
        let observedSet = Set(observed)
        guard desiredSet == observedSet else {
            throw RuntimeAdapterError.outputParseFailed(
                "Structured post-create observation did not preserve the exact guarded Unix socket host path, container path, and mode."
            )
        }
    }

    private func stableMountOrdering(
        _ lhs: RuntimeMountReference,
        _ rhs: RuntimeMountReference
    ) -> Bool {
        if lhs.target != rhs.target { return lhs.target < rhs.target }
        if lhs.source != rhs.source { return lhs.source < rhs.source }
        if lhs.kind != rhs.kind { return lhs.kind.rawValue < rhs.kind.rawValue }
        if lhs.access != rhs.access { return lhs.access.rawValue < rhs.access.rawValue }
        if lhs.mode != rhs.mode { return (lhs.mode ?? "") < (rhs.mode ?? "") }
        return (lhs.sizeBytes ?? 0) < (rhs.sizeBytes ?? 0)
    }

    private func executeDelete(
        _ action: PlannedRuntimeAction,
        context: RuntimeMutationContext,
        codec: AppleContainerCLICodec,
        executable: ResolvedRuntimeExecutable
    ) async throws -> RuntimeEvent {
        guard action.isDestructive else {
            throw RuntimeAdapterError.commandRejected(
                classification: .mutating,
                message: "Delete-managed-container requires an explicitly destructive planned action."
            )
        }
        let containerID = action.resourceIdentifier
        guard RuntimeManagedResourceIdentity.isSupportedIdentifier(containerID) else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy("Delete-managed-container requires an exact supported Hostwright resource identifier.")
        }
        let ownedService = try await exactOwnedService(
            action,
            context: context
        )
        guard let ownedService else {
            throw RuntimeAdapterError.outputParseFailed(
                "Structured pre-delete observation did not find the exact owned resource."
            )
        }
        let socketLeases = try RuntimeUnixSocketPublicationSecurity
            .prepareForDelete(
                ownedService.publishedSockets,
                context: context,
                resourceIdentifier: containerID
            )
        let spec = AppleContainerCommand.spec(
            kind: .deleteContainer(containerID: containerID),
            codec: codec,
            executable: executable
        )
        try RuntimeCommandPolicy.validateDeleteManagedContainerMutation(spec)
        let result = try await runRedacted(spec)
        try codec.discardMutationOutput(result.standardOutput)
        try await verifyMutation(
            action,
            expected: .absent,
            context: context,
            codec: codec,
            executable: executable
        )
        try RuntimeUnixSocketPublicationSecurity.finalizeDelete(
            socketLeases
        )
        return RuntimeEvent(
            identity: action.identity,
            severity: .info,
            message: "Deleted and verified managed container \(action.identity.displayName).",
            resourceIdentifier: containerID
        )
    }

    private enum MutationPostcondition {
        case present
        case running
        case stopped
        case exited
        case absent
    }

    @discardableResult
    private func verifyMutation(
        _ action: PlannedRuntimeAction,
        expected: MutationPostcondition,
        context: RuntimeMutationContext,
        codec: AppleContainerCLICodec,
        executable: ResolvedRuntimeExecutable
    ) async throws -> ObservedRuntimeService? {
        let service = try await exactOwnedService(
            action,
            context: context
        )
        let lifecycle = service?.lifecycleState
        let satisfied: Bool
        switch expected {
        case .present:
            satisfied = lifecycle != nil && lifecycle != .missing
        case .running:
            satisfied = lifecycle == .running
        case .stopped:
            satisfied = lifecycle == .stopped || lifecycle == .exited
        case .exited:
            satisfied = lifecycle == .exited
        case .absent:
            satisfied = lifecycle == nil
        }
        guard satisfied else {
            throw RuntimeAdapterError.outputParseFailed(
                "Structured post-mutation observation did not satisfy the exact owned-resource postcondition."
            )
        }
        return service
    }

    private func exactOwnedLifecycle(
        _ action: PlannedRuntimeAction,
        context: RuntimeMutationContext
    ) async throws -> RuntimeLifecycleState? {
        try await exactOwnedService(
            action,
            context: context
        )?.lifecycleState
    }

    private func exactOwnedService(
        _ action: PlannedRuntimeAction,
        context: RuntimeMutationContext
    ) async throws -> ObservedRuntimeService? {
        let desiredServices = action.desiredService.map { [$0] } ?? []
        let identityVersion = RuntimeManagedResourceIdentity.isLegacyIdentifier(action.resourceIdentifier)
            ? 1
            : RuntimeManagedResourceIdentity.currentVersion
        let desiredState = DesiredRuntimeState(
            projectName: action.identity.projectName,
            services: desiredServices,
            ownedResourceHints: [
                RuntimeOwnedResourceHint(
                    resourceIdentifier: action.resourceIdentifier,
                    identity: action.identity,
                    identityVersion: identityVersion,
                    ownership: RuntimeInventoryOwnershipEvidence(
                        resourceUUID: context.resourceUUID,
                        projectUUID: context.projectResourceUUID,
                        resourceGeneration: context.resourceGeneration,
                        projectGeneration: context.projectGeneration,
                        providerID: context.providerID,
                        providerGeneration: context.providerGeneration,
                        fencingToken: context.fencingToken
                    )
                )
            ]
        )
        let observed = try await readOnlyAdapter.observe(desiredState: desiredState)
        let matching = observed.services.filter {
            $0.identity == action.identity && $0.resourceIdentifier == action.resourceIdentifier
        }
        guard matching.count <= 1 else {
            throw RuntimeAdapterError.outputParseFailed(
                "Structured owned-resource observation returned conflicting exact matches."
            )
        }
        return matching.first
    }

    private func runRedacted(_ spec: RuntimeCommandSpec, activating: Bool = false) async throws -> RuntimeCommandResult {
        do {
            if activating { try RuntimeActivationAuthority.validate() }
            return try await processRunner.run(spec).redacted(using: redactionPolicy)
        } catch let error as RuntimeAdapterError {
            throw error.redacted(using: redactionPolicy, exactValues: spec.sensitiveValues)
        }
    }

    private func validateActionPreflight(_ action: PlannedRuntimeAction) throws {
        switch action.kind {
        case .create:
            guard let desiredService = action.desiredService,
                  action.identity == desiredService.identity,
                  RuntimeManagedResourceIdentity.isScopedCurrentIdentifier(
                      action.resourceIdentifier,
                      for: desiredService.identity
                  ) else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy(
                    "Create-missing-service requires exact desired identity and scoped resource bindings."
                )
            }
            try RuntimeCreateSubsetPolicy.validate(desiredService, providerID: .appleContainerCLI)
        case .start:
            guard RuntimeManagedResourceIdentity.isSupportedIdentifier(action.resourceIdentifier) else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy(
                    "Start-managed-service requires an exact supported Hostwright resource identifier."
                )
            }
        case .restart:
            guard action.isDestructive,
                  RuntimeManagedResourceIdentity.isSupportedIdentifier(action.resourceIdentifier) else {
                throw RuntimeAdapterError.commandRejected(
                    classification: .mutating,
                    message: "Restart-managed-service requires an explicit destructive action and exact owned identifier."
                )
            }
        case .stop:
            guard action.isDestructive,
                  RuntimeManagedResourceIdentity.isSupportedIdentifier(action.resourceIdentifier) else {
                throw RuntimeAdapterError.commandRejected(
                    classification: .mutating,
                    message: "Migration quiescence requires an explicit destructive action and exact owned identifier."
                )
            }
        case .remove:
            guard action.isDestructive,
                  RuntimeManagedResourceIdentity.isSupportedIdentifier(action.resourceIdentifier) else {
                throw RuntimeAdapterError.commandRejected(
                    classification: .mutating,
                    message: "Delete-managed-container requires an explicit destructive action and exact owned identifier."
                )
            }
        case .update, .noOp:
            throw RuntimeAdapterError.mutationUnavailableByPolicy(
                "Runtime action '\(action.kind.rawValue)' is not available."
            )
        }
    }
}

public enum AppleContainerImageListParser {
    public static func contains(_ image: String, in output: String, redactionPolicy: RuntimeRedactionPolicy = .default) throws -> Bool {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return false
        }

        do {
            let object = try JSONSerialization.jsonObject(with: Data(trimmed.utf8))
            guard let list = object as? [Any] else {
                throw RuntimeAdapterError.outputParseFailed("Apple container image list output was not a JSON array.")
            }

            if list.isEmpty {
                return false
            }

            if let strings = list as? [String] {
                return strings.contains(image)
            }

            for item in list {
                guard let object = item as? [String: Any],
                      let configuration = object["configuration"] as? [String: Any] else {
                    throw RuntimeAdapterError.outputParseFailed(
                        "Unsupported Apple container image list item shape: \(redactionPolicy.redact(trimmed))"
                    )
                }

                let names = imageNames(in: configuration)
                guard !names.isEmpty else {
                    throw RuntimeAdapterError.outputParseFailed(
                        "Apple container image list item did not include a supported image name: \(redactionPolicy.redact(trimmed))"
                    )
                }

                if names.contains(image) {
                    return true
                }
            }

            return false
        } catch let error as RuntimeAdapterError {
            throw error.redacted(using: redactionPolicy)
        } catch {
            throw RuntimeAdapterError.outputParseFailed(
                "Failed to parse Apple container image list output: \(redactionPolicy.redact(trimmed))"
            )
        }
    }

    private static func imageNames(in configuration: [String: Any]) -> Set<String> {
        var names = Set<String>()
        if let name = configuration["name"] as? String {
            names.insert(name)
        }
        if let descriptor = configuration["descriptor"] as? [String: Any],
           let annotations = descriptor["annotations"] as? [String: String] {
            for key in ["com.apple.containerization.image.name", "io.containerd.image.name", "org.opencontainers.image.ref.name"] {
                if let value = annotations[key] {
                    names.insert(value)
                }
            }
        }
        return names
    }
}
