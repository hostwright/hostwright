#if HOSTWRIGHT_TEST_RUNTIME
import Darwin
import Foundation
import HostwrightCore
import HostwrightDaemonCore
import HostwrightReconciler
import HostwrightRuntime

actor HostwrightTestRecordingRuntime: RuntimeAdapter {
    struct Action: Codable, Equatable, Sendable {
        let kind: String
        let service: String
        let resource: String
    }

    private struct Resource: Codable {
        let project: String
        let service: String
        let instance: String?
        let image: String
        let mounts: [RuntimeInventoryMount]?
        let networks: [RuntimeInventoryNetworkAttachment]?
        let ports: [RuntimeInventoryPort]?
        var lifecycle: RuntimeInventoryLifecycleState
        var ownership: RuntimeInventoryOwnershipEvidence?
        var runtimeInstanceUUID: UUID?

        var identity: RuntimeServiceIdentity {
            RuntimeServiceIdentity(projectName: project, serviceName: service, instanceName: instance)
        }
    }

    private struct State: Codable {
        var resources: [String: Resource] = [:]
        var actions: [Action] = []
        var networks: [String: RuntimeInventoryNetwork]?
    }

    static let providerID = RuntimeProviderID(rawValue: "hostwright-test-recording-v1")
    static let lifecycleBinding = RuntimeProviderID.appleContainerCLI
    static let stateFile = "recording-runtime.json"
    private static let runtimeCapabilities: [RuntimeCapability] = [.readOnlyObservation, .lifecycleMutation, .logStreaming]
    nonisolated let serviceMap: RecordingServiceMap
    nonisolated let outbound: RecordingGateway?
    private let homeDirectory: URL
    private let bindingID: RuntimeProviderID

    init(homeDirectory: URL, useLifecycleBinding: Bool = false, serviceMap: RecordingServiceMap = .init(),
         outbound: RecordingGateway? = nil) {
        self.outbound = outbound
        self.serviceMap = serviceMap
        self.homeDirectory = homeDirectory
        // The isolated daemon uses the same stable storage binding as the lifecycle adapter fixtures.
        self.bindingID = useLifecycleBinding ? Self.lifecycleBinding : Self.providerID
    }

    func metadata() async -> RuntimeAdapterMetadata {
        RuntimeAdapterMetadata(
            providerID: bindingID,
            adapterName: "HostwrightTestRecordingRuntime",
            adapterVersion: "1",
            runtimeName: Self.providerID.rawValue,
            runtimeVersion: "1.1.0",
            supportsMutation: true,
            capabilities: Self.runtimeCapabilities
        )
    }

    func capabilities() async throws -> [RuntimeCapability] {
        Self.runtimeCapabilities
    }

    func capabilitySnapshot() async throws -> RuntimeCapabilitySnapshot {
        snapshot
    }

    private var snapshot: RuntimeCapabilitySnapshot {
        let supportedFeatures: Set<RuntimeProviderFeature> = [.observation, .lifecycle, .cleanup]
        return RuntimeCapabilitySnapshot(
            descriptor: RuntimeProviderDescriptor(
                providerID: bindingID,
                components: [
                    RuntimeProviderComponent(identifier: .appleContainerCLI, version: "1.1.0", build: "109", fingerprint: "099d8db0"),
                    RuntimeProviderComponent(identifier: .appleContainerAPIService, version: "1.1.0", build: "109", fingerprint: "099d8db0")
                ],
                minimumMacOSVersion: RuntimeProviderCapabilityContract.minimumMacOSVersion,
                supportedArchitectures: [.arm64]
            ),
            host: RuntimeProviderHostPlatform(
                macOSVersion: RuntimeProviderCapabilityContract.minimumMacOSVersion,
                macOSBuild: "25F90",
                architecture: .arm64
            ),
            features: RuntimeProviderFeature.knownValues.map { feature in
                let supported = supportedFeatures.contains(feature)
                return RuntimeProviderFeatureStatus(
                    feature: feature,
                    state: supported ? .available : .unavailable,
                    reason: supported ? .implemented : .notImplemented
                )
            }
        )
    }

    func inventory() async throws -> RuntimeInventory {
        let state = try load()
        let containers = try state.resources.map { identifier, resource in
            let labels: [RuntimeInventoryLabel]
            if let owner = resource.ownership {
                let context = RuntimeMutationContext(
                    providerID: owner.providerID,
                    capabilitySHA256: snapshot.canonicalSHA256,
                    operationID: "recorded-inventory",
                    resourceUUID: owner.resourceUUID,
                    resourceGeneration: owner.resourceGeneration,
                    projectResourceUUID: owner.projectUUID,
                    projectGeneration: owner.projectGeneration,
                    providerGeneration: owner.providerGeneration,
                    fencingToken: owner.fencingToken
                )
                labels = try RuntimeManagedResourceIdentity.labels(
                    for: resource.identity,
                    resourceIdentifier: identifier,
                    context: context
                ).map { RuntimeInventoryLabel(key: $0.key, value: $0.value) }
            } else {
                labels = []
            }
            return RuntimeInventoryContainer(
                runtimeID: resource.runtimeInstanceUUID?.uuidString.lowercased() ??
                    HostwrightResourceUUID.legacy(kind: "recording-runtime-instance", identifier: identifier),
                name: identifier,
                imageID: Self.recordedDigest(resource.image),
                imageReference: resource.image,
                lifecycle: resource.lifecycle,
                health: RuntimeInventoryHealth(availability: .notConfigured),
                labels: labels,
                ownership: resource.ownership,
                initConfiguration: RuntimeInventoryInitConfiguration(executable: "rehearsal", arguments: [], environment: []),
                ports: resource.ports ?? [],
                mounts: resource.mounts ?? [],
                networks: resource.networks ?? [],
                services: []
            )
        }
        return try RuntimeInventoryBuilder.buildRecordingLedger(
            machine: RuntimeInventoryMachine(
                state: .running,
                operatingSystem: "macos",
                architecture: "arm64",
                runtimeVersion: "1.1.0",
                services: [RuntimeInventoryService(identifier: "recording-runtime", state: .running, required: true)]
            ),
            containers: containers, networks: (state.networks ?? [:]).values.sorted { $0.runtimeID < $1.runtimeID }
        )
    }

    func observe(desiredState: DesiredRuntimeState) async throws -> ObservedRuntimeState {
        let services = try load().resources.sorted(by: { $0.key < $1.key }).compactMap { identifier, resource in
            guard resource.project == desiredState.projectName else { return nil as ObservedRuntimeService? }
            return ObservedRuntimeService(
                identity: resource.identity,
                resourceIdentifier: identifier,
                image: resource.image,
                lifecycleState: RuntimeLifecycleState(rawValue: resource.lifecycle.rawValue) ?? .unknown,
                healthState: .notConfigured,
                ports: (resource.ports ?? []).map {
                    RuntimePortMapping(hostPort: $0.hostPort, containerPort: $0.containerPort,
                        protocolName: $0.protocolName == .tcp ? .tcp : .udp, bindAddress: $0.hostAddress)
                },
                networks: (resource.networks ?? []).map { RuntimeNetworkAttachment(name: $0.networkID) },
                mounts: (resource.mounts ?? []).map {
                    RuntimeMountReference(source: $0.source, target: $0.target,
                        kind: RuntimeMountKind(rawValue: $0.kind.rawValue) ?? .bind,
                        access: $0.access == .readOnly ? .readOnly : .readWrite)
                },
                ownership: resource.ownership
            )
        }
        return ObservedRuntimeState(
            projectName: desiredState.projectName,
            services: services,
            adapterMetadata: await metadata(),
            capabilitySHA256: snapshot.canonicalSHA256
        )
    }

    func plan(desiredState: DesiredRuntimeState, observedState: ObservedRuntimeState) async throws -> RuntimePlan {
        ReconciliationPlanner().plan(desired: desiredState, observed: observedState)
    }

    func logs(for service: ObservedRuntimeService, tail: Int) async throws -> RuntimeLogResult {
        guard tail > 0 else { throw RuntimeAdapterError.outputParseFailed("The recording log tail must be positive.") }
        let state = try load()
        guard let resource = state.resources[service.resourceIdentifier], resource.identity == service.identity,
              resource.ownership == service.ownership else { throw Self.missingResource }
        let actions = state.actions.filter { $0.resource == service.resourceIdentifier }
        let created = actions.lastIndex { $0.kind == PlannedRuntimeActionKind.create.rawValue } ?? actions.endIndex
        let text = actions[created...].suffix(tail)
            .map { "Recorded \($0.kind) \($0.service)" }.joined(separator: "\n")
        return RuntimeLogResult(identity: service.identity, text: text, lineLimit: tail)
    }

    func runtimeVersion() async throws -> String { "1.1.0" }

    private static func recordedDigest(_ reference: String) -> String? {
        let parts = reference.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].utf8.count == 71,
              parts[1].range(of: "^sha256:[a-f0-9]{64}$", options: .regularExpression) != nil else { return nil }
        return String(parts[1])
    }

    func localImageEvidence(for imageReference: String) async throws -> RuntimeLocalImageEvidence {
        guard let digest = Self.recordedDigest(imageReference) else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy(
                "The recording runtime requires a digest-pinned image."
            )
        }
        return RuntimeLocalImageEvidence(
            reference: imageReference,
            descriptorDigest: String(digest),
            variantDigest: String(digest),
            architecture: "arm64",
            operatingSystem: "linux"
        )
    }

    func recordedActions() throws -> [Action] { try load().actions }

    func recordReplicaExec(service: ObservedRuntimeService, instance: UUID, arguments: [String]) throws -> RuntimeReplicaExecResult {
        try Task.checkCancellation()
        guard arguments == ["/bin/true"] else {
            throw RuntimeInteractiveError.capabilityUnavailable(operation: .exec, reason: "The recording rehearsal supports only /bin/true.")
        }
        var state = try load()
        guard let resource = state.resources[service.resourceIdentifier], resource.identity == service.identity,
              resource.ownership == service.ownership, resource.runtimeInstanceUUID == instance,
              resource.lifecycle == .running else { throw Self.missingResource }
        state.actions.append(.init(kind: "exec", service: resource.service, resource: service.resourceIdentifier))
        try save(state)
        return .init(exitCode: 0, standardOutput: "", standardError: "", truncated: false)
    }

    func execute(_ action: PlannedRuntimeAction, confirmation: RuntimeMutationConfirmation?) async throws -> RuntimeEvent {
        let event = RuntimeEvent(
            identity: action.identity,
            message: "Recorded rehearsal action",
            resourceIdentifier: action.resourceIdentifier
        )
        guard action.kind != .noOp else { return event }
        guard confirmation?.confirmed == true else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy("Recording runtime mutation requires confirmation.")
        }
        let context = confirmation?.context
        if bindingID == Self.lifecycleBinding {
            guard let context, context.validationIssue == nil,
                  context.providerID == bindingID, context.capabilitySHA256 == snapshot.canonicalSHA256 else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy(
                    "Recording runtime lifecycle mutation requires the exact provider context."
                )
            }
        }

        var state = try load()
        let identifier = action.resourceIdentifier
        let previous = state.resources[identifier]
        let ownership = context.map {
            RuntimeInventoryOwnershipEvidence(
                resourceUUID: $0.resourceUUID,
                projectUUID: $0.projectResourceUUID,
                resourceGeneration: $0.resourceGeneration,
                projectGeneration: $0.projectGeneration,
                providerID: $0.providerID,
                providerGeneration: $0.providerGeneration,
                fencingToken: $0.fencingToken
            )
        }
        if let previous {
            guard previous.identity == action.identity,
                  Self.ownsSameResource(previous.ownership, ownership) else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy(
                    "The recorded resource does not match the mutation ownership."
                )
            }
        }
        if let witness = action.stopWitness {
            guard witness.isValid, let previous, let previousFence = previous.ownership?.fencingToken,
                  let nextFence = ownership?.fencingToken,
                  witness.runtimeInstanceID == previous.runtimeInstanceUUID?.uuidString.lowercased(),
                  [witness.sourceFencingToken, nextFence].contains(previousFence),
                  action.kind == .stop || (action.kind == .remove && previous.lifecycle != .running && previousFence == nextFence) else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy("The recorded instance does not match the exact stop witness.")
            }
        }
        if let desired = action.desiredService, action.kind == .create || action.kind == .update {
            for attachment in desired.networks {
                guard let owner = state.networks?[attachment.networkRuntimeIdentifier]?.ownership,
                      owner.resourceUUID == attachment.networkResourceUUID,
                      owner.projectUUID == context?.projectResourceUUID, owner.providerID == bindingID,
                      owner.providerGeneration == context?.providerGeneration,
                      owner.projectGeneration == context?.projectGeneration else { throw networkRefusal }
            }
        }
        switch action.kind {
        case .create:
            guard previous == nil else { return event }
            state.resources[identifier] = try Self.resource(action, lifecycle: .created, ownership: ownership, instance: UUID())
        case .update:
            guard let previous else { throw Self.missingResource }
            state.resources[identifier] = try Self.resource(
                action, lifecycle: previous.lifecycle, ownership: ownership, instance: previous.runtimeInstanceUUID
            )
        case .start, .restart, .stop:
            guard var previous else { throw Self.missingResource }
            let next: RuntimeInventoryLifecycleState = action.kind == .stop ? .stopped : .running
            if action.kind != .restart, previous.lifecycle == next { return event }
            previous.lifecycle = next
            previous.ownership = ownership
            if action.kind != .stop { previous.runtimeInstanceUUID = UUID() }
            state.resources[identifier] = previous
        case .remove:
            guard previous != nil else { return event }
            state.resources.removeValue(forKey: identifier)
        case .noOp:
            return event
        }
        state.actions.append(Action(kind: action.kind.rawValue, service: action.identity.serviceName, resource: identifier))
        try RuntimeActivationAuthority.validate()
        try save(state)
        return event
    }

    private static let missingResource = RuntimeAdapterError.outputParseFailed("The recorded resource is absent.")

    private static func ownsSameResource(
        _ previous: RuntimeInventoryOwnershipEvidence?,
        _ next: RuntimeInventoryOwnershipEvidence?
    ) -> Bool {
        switch (previous, next) {
        case (nil, nil):
            return true
        case let (previous?, next?):
            return previous.resourceUUID == next.resourceUUID &&
                previous.projectUUID == next.projectUUID &&
                previous.resourceGeneration == next.resourceGeneration &&
                previous.providerID == next.providerID &&
                previous.providerGeneration == next.providerGeneration &&
                previous.projectGeneration <= next.projectGeneration
        default:
            return false
        }
    }

    private static func resource(
        _ action: PlannedRuntimeAction,
        lifecycle: RuntimeInventoryLifecycleState,
        ownership: RuntimeInventoryOwnershipEvidence?,
        instance: UUID?
    ) throws -> Resource {
        guard let desired = action.desiredService, desired.identity == action.identity else {
            throw RuntimeAdapterError.outputParseFailed("The recording action lacks the exact desired service.")
        }
        let mounts = try desired.mounts.map { mount in
            guard let kind = RuntimeInventoryMountKind(rawValue: mount.kind.rawValue) else {
                throw RuntimeAdapterError.outputParseFailed("The recording action contains an unknown mount kind.")
            }
            return RuntimeInventoryMount(source: mount.source, target: mount.target, kind: kind,
                access: mount.access == .readOnly ? .readOnly : .readWrite)
        }
        return Resource(
            project: action.identity.projectName,
            service: action.identity.serviceName,
            instance: action.identity.instanceName,
            image: desired.image,
            mounts: mounts,
            networks: desired.networks.map {
                RuntimeInventoryNetworkAttachment(networkID: $0.networkRuntimeIdentifier, addresses: [])
            },
            ports: desired.ports.map {
                RuntimeInventoryPort(hostAddress: $0.bindAddress, hostPort: $0.hostPort, containerPort: $0.containerPort,
                    protocolName: $0.protocolName == .tcp ? .tcp : .udp)
            },
            lifecycle: lifecycle,
            ownership: ownership,
            runtimeInstanceUUID: instance
        )
    }

    private var ledger: RecordingLedger<State> { .init(stateURL: homeDirectory.appendingPathComponent(Self.stateFile)) }
    private func load() throws -> State { try ledger.load(default: State()) }
    private func save(_ state: State) throws { try ledger.save(state) }
}

struct RecordingLedger<State: Codable>: Sendable {
    let stateURL: URL
    private static var maximumStateBytes: Int { 8 * 1_024 * 1_024 }

    func load(default initial: State) throws -> State { try read() ?? initial }

    func read(privateFile: Bool = false) throws -> State? {
        let descriptor = open(stateURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw DaemonError.invalidConfiguration("The recording runtime state file cannot be opened safely.")
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == geteuid(), metadata.st_nlink == 1,
              metadata.st_mode & (privateFile ? 0o077 : (S_IWGRP | S_IWOTH)) == 0,
              metadata.st_size > 0, metadata.st_size <= Self.maximumStateBytes,
              let data = try file.read(upToCount: Self.maximumStateBytes + 1),
              data.count == Int(metadata.st_size) else {
            throw DaemonError.invalidConfiguration("The recording runtime state file is unsafe.")
        }
        return try JSONDecoder().decode(State.self, from: data)
    }

    func save(_ state: State) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        guard data.count <= Self.maximumStateBytes else {
            throw DaemonError.invalidConfiguration("The recording runtime state size limit was reached.")
        }
        try data.write(to: stateURL, options: .atomic)
    }
}

extension HostwrightTestRecordingRuntime: RuntimeNetworkProvider {
    private var networkRefusal: RuntimeAdapterError {
        .mutationUnavailableByPolicy("Recording network identity, ownership or capability does not match.")
    }

    func networkCapabilities() async throws -> RuntimeNetworkProviderCapabilities {
        guard bindingID == Self.lifecycleBinding else { throw networkRefusal }
        return RuntimeNetworkProviderCapabilities(providerID: bindingID,
            operations: RuntimeNetworkProviderCapabilities.appleContainerCLI.operations,
            modes: [.nat], ipv4AddressModes: [.automatic], ipv6AddressModes: [.automatic],
            attachmentTiming: .containerCreateOnly, hostAccess: .unavailable, networkPolicy: .unavailable)
    }

    func networkInspect(_ request: RuntimeNetworkInspectRequest) async throws -> RuntimeNetworkOperationResult {
        let identity = request.identity
        let network = try load().networks?[identity.runtimeIdentifier]
        guard bindingID == Self.lifecycleBinding, network == nil || (network?.ownership?.resourceUUID == identity.resourceUUID &&
            network?.ownership?.projectUUID == identity.projectUUID) else { throw networkRefusal }
        return RuntimeNetworkOperationResult(providerID: bindingID, operation: .inspect,
            networkRuntimeIdentifier: identity.runtimeIdentifier, networkResourceUUID: identity.resourceUUID,
            state: network == nil ? .missing : .present, verified: true, observedNetwork: network)
    }

    func networkCreate(_ request: RuntimeNetworkCreateRequest, context: RuntimeMutationContext) async throws -> RuntimeNetworkOperationResult {
        let identity = request.identity
        let name = identity.runtimeIdentifier
        guard bindingID == Self.lifecycleBinding, context.providerID == bindingID,
              context.capabilitySHA256 == snapshot.canonicalSHA256, request.mode == .nat,
              request.ipv4 == .automatic, request.ipv6 == .automatic else { throw networkRefusal }
        let labels = try RuntimeNetworkOwnership.labels(for: identity, context: context, userLabels: request.labels)
        let owner = RuntimeInventoryOwnershipEvidence(resourceUUID: context.resourceUUID, projectUUID: context.projectResourceUUID,
            resourceGeneration: context.resourceGeneration, projectGeneration: context.projectGeneration,
            providerID: context.providerID, providerGeneration: context.providerGeneration, fencingToken: context.fencingToken)
        var state = try load()
        var networks = state.networks ?? [:]
        let addresses: [String]
        if let existing = networks[name] {
            addresses = existing.addresses
        } else {
            // These subnets exist only in the private rehearsal ledger. No host routes are installed.
            let used = Set(networks.values.flatMap(\.addresses))
            guard let slot = (1...254).first(where: { !used.contains("192.168.\($0).0/24") }) else { throw networkRefusal }
            addresses = ["192.168.\(slot).0/24", "192.168.\(slot).1", "fd88:\(slot)::/64", "fd88:\(slot)::1"]
        }
        let network = RuntimeInventoryNetwork(runtimeID: name, name: name, kind: request.mode.rawValue,
            addresses: addresses, labels: labels.sorted { $0.key < $1.key }.map {
                RuntimeInventoryLabel(key: $0.key, value: $0.value)
            }, ownership: owner)
        if let old = networks[name] {
            guard old == network else { throw networkRefusal }
        } else {
            guard !networks.values.contains(where: { $0.ownership?.resourceUUID == identity.resourceUUID }) else { throw networkRefusal }
            networks[name] = network
            state.networks = networks
            try RuntimeActivationAuthority.validate()
            try save(state)
        }
        return RuntimeNetworkOperationResult(providerID: bindingID, operation: .create, networkRuntimeIdentifier: name,
            networkResourceUUID: identity.resourceUUID, state: .present, verified: true, observedNetwork: network)
    }

    func networkDelete(_ request: RuntimeNetworkDeleteRequest, context: RuntimeMutationContext) async throws -> RuntimeNetworkOperationResult {
        let identity = request.identity
        let name = identity.runtimeIdentifier
        var state = try load()
        guard bindingID == Self.lifecycleBinding, context.providerID == bindingID,
              context.capabilitySHA256 == snapshot.canonicalSHA256, context.validationIssue == nil,
              context.resourceUUID == identity.resourceUUID, context.projectResourceUUID == identity.projectUUID,
              !state.resources.values.contains(where: { $0.networks?.contains(where: { $0.networkID == name }) == true }),
              let owner = request.expectedOwnership, owner == state.networks?[name]?.ownership,
              owner.resourceUUID == context.resourceUUID, owner.projectUUID == context.projectResourceUUID,
              owner.providerID == bindingID, owner.providerGeneration == context.providerGeneration,
              owner.projectGeneration == context.projectGeneration, owner.resourceGeneration == context.resourceGeneration - 1
        else { throw networkRefusal }
        try RuntimeActivationAuthority.validate()
        state.networks?[name] = nil
        try save(state)
        return RuntimeNetworkOperationResult(providerID: bindingID, operation: .delete, networkRuntimeIdentifier: name,
            networkResourceUUID: identity.resourceUUID, state: .missing, verified: true)
    }

    func networkAttach(_ request: RuntimeNetworkAttachmentRequest, context: RuntimeMutationContext) async throws -> RuntimeNetworkOperationResult {
        throw networkRefusal
    }

    func networkDetach(_ request: RuntimeNetworkAttachmentRequest, context: RuntimeMutationContext) async throws -> RuntimeNetworkOperationResult {
        throw networkRefusal
    }
}
#endif

#if HOSTWRIGHT_TEST_RUNTIME
import HostwrightCLI

extension HostwrightTestRecordingRuntime: RecordingReadinessProviding {
    nonisolated func approvesReadiness(_ desired: DesiredRuntimeService, projectUUID: String) -> Bool {
        approvedPort(desired, projectUUID: projectUUID) != nil
    }

    private nonisolated func approvedPort(_ desired: DesiredRuntimeService, projectUUID: String) -> UInt16? {
        guard let project = UUID(uuidString: projectUUID),
              desired.entrypoint == ["python3", "-B", "/opt/hostwright-proof/cluster-proof-workload.py"],
              let value = desired.command.last, let port = UInt16(value),
              desired.command == ["--bind", "0.0.0.0", "--port", String(port)],
              desired.probes.startup == nil, desired.probes.liveness == nil,
              case .exec(let action) = desired.probes.readiness?.action,
              action.command == ["python3", "-B", "-c",
                "from urllib.request import urlopen; assert urlopen('http://127.0.0.1:\(port)/readyz', timeout=2).read() == b'ready\\n'"],
              let destination = try? serviceMap.require(project: project, service: desired.logicalServiceName, port: port) else {
            return nil
        }
        return destination
    }

    func checkReadiness(
        _ request: RuntimeProbeExecutionRequest, desired: DesiredRuntimeService, owner: RuntimeInventoryOwnershipEvidence
    ) async -> RuntimeProbeAttemptResult {
        func result(_ outcome: RuntimeProbeAttemptOutcome) -> RuntimeProbeAttemptResult {
            .init(outcome: outcome, completedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1000),
                  diagnosticRedacted: "Recording worker loopback readiness check.")
        }
        func instance() throws -> UUID? {
            guard let resource = try load().resources[request.resourceIdentifier],
                  resource.identity == desired.identity, resource.lifecycle == .running,
                  resource.ownership == owner, resource.image == desired.image else { return nil }
            return resource.runtimeInstanceUUID
        }
        guard request.kind == .readiness, request.timeoutSeconds > 0,
              request.action == desired.probes.readiness?.action, owner.providerID == bindingID,
              let port = approvedPort(desired, projectUUID: owner.projectUUID),
              let original = try? instance() else { return result(.unavailable) }
        do {
            let ready = try await DaemonClusterServiceSocket.checkRecordingReadiness(
                port: port, timeout: .seconds(min(2, request.timeoutSeconds)))
            try Task.checkCancellation()
            guard try instance() == original else { return result(.unavailable) }
            return result(ready ? .succeeded : .failed)
        } catch {
            return result(Task.isCancelled ? .cancelled : .failed)
        }
    }
}
#endif
