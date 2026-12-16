#if HOSTWRIGHT_TEST_RUNTIME
import Darwin
import Foundation
import HostwrightCore
import HostwrightRuntime

/// In-process S8 helper. Never starts a helper executable or runs image commands.
actor RecordingRolloutHelper: ContainerizationHelperBackend {
    typealias MutationResult = ContainerizationHelperMutationResult
    private struct Replica: Codable, Equatable {
        let instance: UUID
        let name: String
        let image: ContainerizationHelperImageEvidence
        var labels: [RuntimeInventoryLabel]
        var owner: RuntimeInventoryOwnershipEvidence
        var contexts: [RuntimeMutationContext]
        var lifecycle: RuntimeInventoryLifecycleState
    }

    private let ledger: RecordingLedger<[String: Replica]>
    private let services: RecordingServiceMap
    private let refusal = ContainerizationHelperBackendError.rejected("Outside the recording-rollout-v1 workload.")

    static let filename = "recording-rollout-images.json"
    private let images: Set<String>

    init?(home: URL, services: RecordingServiceMap) throws {
        let approval = RecordingLedger<[String]>(stateURL: home.appendingPathComponent(Self.filename))
        guard let references = try approval.read(privateFile: true) else { return nil }
        guard references.count == 2, Set(references).count == 2, references.allSatisfy({
            $0.wholeMatch(of: /hostwright-proof-workload@sha256:[a-f0-9]{64}/) != nil
        }) else { throw ContainerizationHelperServiceError.invalidPayload }
        images = Set(references)
        ledger = .init(stateURL: home.appendingPathComponent("recording-rollout.json"))
        self.services = services
    }

    nonisolated func adapter() throws -> AppleContainerizationRuntimeAdapter {
        let dispatcher = ContainerizationHelperDispatcher(backend: self, expectedCapabilityDigest: Self.snapshot.canonicalSHA256)
        let transport = ContainerizationHelperClientTransport { frame, _, _, _ in
            let reply = try await dispatcher.dispatch(frame: frame, nowUnixMilliseconds: Int64(Date().timeIntervalSince1970 * 1000))
            return .init(frame: reply, peerProcessID: getpid())
        }
        let launcher = ContainerizationHelperProcessLauncher { _ in throw ContainerizationHelperServiceError.invalidPayload }
        let root = URL(fileURLWithPath: "/recording-rollout-v1")
        let config = try ContainerizationHelperClientConfiguration(executableURL: root.appendingPathComponent("disabled"),
            configurationURL: root.appendingPathComponent("unused"), runtimeDirectoryURL: root)
        return .init(client: .init(configuration: config, launcher: launcher, transport: transport))
    }

    private static let snapshot = RuntimeCapabilitySnapshot(descriptor: .init(providerID: .appleContainerization, components: [
        .init(identifier: .appleContainerizationHelper, version: "1.1.0", build: "recording-rollout-v1", fingerprint: String(repeating: "a", count: 64)),
        .init(identifier: .containerizationHelperProtocolV1, version: RuntimeProviderCapabilityContract.helperProtocolVersion,
              build: ContainerizationHelperExecProbeRequest.protocolBuild, fingerprint: String(repeating: "b", count: 64)),
        .init(identifier: .appleContainerizationFramework, version: RuntimeProviderCapabilityContract.containerizationFrameworkVersion,
              build: "recording", fingerprint: String(repeating: "c", count: 64))
    ], minimumMacOSVersion: RuntimeProviderCapabilityContract.minimumMacOSVersion, supportedArchitectures: [.arm64]),
    host: .init(macOSVersion: RuntimeProviderCapabilityContract.minimumMacOSVersion, macOSBuild: "25A1", architecture: .arm64),
    features: RuntimeProviderFeature.knownValues.map { feature in
        let supported = [RuntimeProviderFeature.observation, .lifecycle, .images, .cleanup].contains(feature)
        return .init(feature: feature, state: supported ? .available : .unavailable, reason: supported ? .implemented : .notImplemented)
    })

    func negotiate() -> RuntimeCapabilitySnapshot { Self.snapshot }

    func observe(_ request: ContainerizationHelperObservePayload) throws -> ContainerizationHelperObservation {
        try inventory()
    }

    func observePassive() throws -> ContainerizationHelperObservation { try inventory() }

    private func verifiedRows() throws -> [String: Replica] {
        let rows = try ledger.load(default: [:])
        guard rows.count <= 2, Set(rows.values.map(\.instance)).count == rows.count,
              Set(rows.values.map { $0.owner.resourceUUID }).count == rows.count,
              rows.values.filter({ $0.lifecycle == .running }).count <= 1 else { throw refusal }
        for (name, row) in rows {
            guard row.name == name, row.lifecycle == .running || row.lifecycle == .stopped,
                  let project = UUID(uuidString: row.owner.projectUUID),
                  let context = row.contexts.last, context.capabilitySHA256 == Self.snapshot.canonicalSHA256,
                  try row.image == localImageEvidence(.init(reference: row.image.reference)) else { throw refusal }
            try services.require(project: project, service: "web", port: 8080)
            _ = try identity(row)
            try ContainerizationHelperInstancePayload(resourceIdentifier: name, runtimeInstanceUUID: row.instance,
                                                      expectedOwnership: row.owner).requireMatching(context)
        }
        return rows
    }

    private func identity(_ row: Replica) throws -> RuntimeServiceIdentity {
        let labels = Dictionary(row.labels.map { ($0.key, $0.value) }, uniquingKeysWith: { _, _ in "" })
        guard labels.count == row.labels.count, let identity = RuntimeManagedResourceIdentity.identity(from: labels),
              RuntimeManagedResourceIdentity.labelsMatch(labels, identity: identity, resourceIdentifier: row.name),
              try RuntimeManagedResourceIdentity.ownershipEvidence(from: labels, expectedProviderID: .appleContainerization) == row.owner
        else { throw refusal }
        return identity
    }

    private func inventory() throws -> ContainerizationHelperObservation {
        let containers = try verifiedRows().values.map { resource in
            RuntimeInventoryContainer(runtimeID: resource.instance.uuidString.lowercased(), name: resource.name,
                imageID: resource.image.variantDigest, imageReference: resource.image.reference, lifecycle: resource.lifecycle,
                health: .init(availability: .unsupported), labels: resource.labels, ownership: resource.owner,
                initConfiguration: .init(executable: "recording-rollout-v1", arguments: [], environment: []),
                ports: [], mounts: [], networks: [], services: [])
        }
        // A missing ledger also reads as empty. Only verified replicas establish a live recorder.
        let services = containers.isEmpty ? [] : [
            RuntimeInventoryService(identifier: "recording-rollout", state: .running, required: true)
        ]
        return try .init(inventory: RuntimeInventoryBuilder.build(
            machine: .init(state: .running, operatingSystem: "macos", architecture: "arm64", runtimeVersion: "recording-rollout-v1", services: services),
            containers: containers, images: [], networks: [], volumes: []))
    }

    func localImageEvidence(_ request: ContainerizationHelperImageRequest) throws -> ContainerizationHelperImageEvidence {
        guard images.contains(request.reference) else { throw refusal }
        let digest = String(request.reference.suffix(71))
        return .init(reference: request.reference, descriptorDigest: digest, variantDigest: digest,
                     architecture: "arm64", operatingSystem: "linux")
    }

    func create(_ request: ContainerizationHelperCreatePayload, context: RuntimeMutationContext) throws -> MutationResult {
        var rows = try verifiedRows()
        let labels = Dictionary(grouping: request.labels, by: \.key)
        guard context.capabilitySHA256 == Self.snapshot.canonicalSHA256, request.logicalServiceName == "web",
              request.command == Self.command, request.networks.isEmpty, request.runDispatchDeadlineMilliseconds == nil,
              request.projectUUID == context.projectResourceUUID, let project = UUID(uuidString: request.projectUUID),
              request.resourceUUID == context.resourceUUID, rows[request.resourceIdentifier] == nil,
              rows.count < 2, !rows.values.contains(where: { $0.lifecycle == .running }),
              !rows.values.contains(where: { $0.owner.resourceUUID == request.resourceUUID }),
              labels.values.allSatisfy({ $0.count == 1 }),
              let owner = try RuntimeManagedResourceIdentity.ownershipEvidence(from: labels.mapValues { $0[0].value },
                  expectedProviderID: .appleContainerization),
              try request.image == localImageEvidence(.init(reference: request.image.reference)) else { throw refusal }
        try services.require(project: project, service: "web", port: 8080)
        let row = Replica(instance: UUID(), name: request.resourceIdentifier, image: request.image, labels: request.labels,
                          owner: owner, contexts: [context], lifecycle: .stopped)
        try ContainerizationHelperInstancePayload(resourceIdentifier: row.name, runtimeInstanceUUID: row.instance,
                                                  expectedOwnership: owner).requireMatching(context)
        _ = try identity(row)
        rows[row.name] = row
        try ledger.save(rows)
        return .init(resourceIdentifier: row.name, lifecycle: .stopped, verified: true)
    }

    private static let command = ["python3", "-B", "/opt/hostwright-proof/cluster-proof-workload.py", "--bind", "0.0.0.0", "--port", "8080"]

    private func change(_ name: String, context: RuntimeMutationContext, target: RuntimeInventoryLifecycleState,
                        exact: ContainerizationHelperInstancePayload? = nil, ordinary: ContainerizationHelperMutationPayload? = nil) throws -> MutationResult {
        var rows = try verifiedRows()
        guard var row = rows[name], target != .running || !rows.values.contains(where: { $0.lifecycle == .running }),
              row.lifecycle == (target == .stopped ? .running : .stopped),
              context.capabilitySHA256 == Self.snapshot.canonicalSHA256,
              context.resourceUUID == row.owner.resourceUUID, context.projectResourceUUID == row.owner.projectUUID,
              let project = UUID(uuidString: row.owner.projectUUID) else { throw refusal }
        try services.require(project: project, service: "web", port: 8080)
        if let exact {
            try exact.requireMatching(context)
            guard exact.runtimeInstanceUUID == row.instance, exact.expectedOwnership == row.owner else { throw refusal }
        } else {
            guard let ordinary, ordinary.resourceUUID == row.owner.resourceUUID, ordinary.expectedExitedInstance == nil,
                  ordinary.expectedOwnership == row.owner, context.validationIssue == nil,
                  context.providerID == row.owner.providerID, context.providerGeneration == row.owner.providerGeneration,
                  context.projectGeneration == row.owner.projectGeneration, context.resourceGeneration == row.owner.resourceGeneration,
                  let previous = row.contexts.last, previous.fencingToken == row.owner.fencingToken else { throw refusal }
            if let witness = ordinary.stopWitness {
                guard target == .stopped, witness.runtimeInstanceID == row.instance.uuidString.lowercased(),
                      witness.sourceFencingToken == row.owner.fencingToken else { throw refusal }
            }
            if context.fencingToken != row.owner.fencingToken {
                guard target != .running, !row.contexts.contains(where: {
                    $0.fencingToken == context.fencingToken || $0.operationID == context.operationID
                }) else { throw refusal }
                let labels = try RuntimeManagedResourceIdentity.labels(for: identity(row), resourceIdentifier: name, context: context)
                guard let owner = try RuntimeManagedResourceIdentity.ownershipEvidence(from: labels, expectedProviderID: .appleContainerization)
                else { throw refusal }
                row.labels = labels.map { .init(key: $0.key, value: $0.value) }.sorted { $0.key < $1.key }
                row.owner = owner
                row.contexts.append(context)
            } else if context != previous {
                throw refusal
            }
        }
        row.lifecycle = target
        rows[name] = target == .missing ? nil : row
        try ledger.save(rows)
        return .init(resourceIdentifier: name, lifecycle: target, verified: true)
    }

    func start(_ request: ContainerizationHelperMutationPayload, context: RuntimeMutationContext) throws -> MutationResult {
        try change(request.resourceIdentifier, context: context, target: .running, ordinary: request)
    }
    func stop(_ request: ContainerizationHelperMutationPayload, context: RuntimeMutationContext) throws -> MutationResult {
        try change(request.resourceIdentifier, context: context, target: .stopped, ordinary: request)
    }
    func delete(_ request: ContainerizationHelperMutationPayload, context: RuntimeMutationContext) throws -> MutationResult {
        try change(request.resourceIdentifier, context: context, target: .missing, ordinary: request)
    }
    func startExact(_ request: ContainerizationHelperInstancePayload, context: RuntimeMutationContext) throws -> MutationResult {
        try change(request.resourceIdentifier, context: context, target: .running, exact: request)
    }
    func stopExact(_ request: ContainerizationHelperInstancePayload, context: RuntimeMutationContext) async throws -> MutationResult {
        let result = try change(request.resourceIdentifier, context: context, target: .stopped, exact: request)
        // Model shutdown latency in the recording worker. Suspend after persisting the stop
        // so a concurrent cluster status request can inspect the predecessor before replacement.
        try await Task.sleep(for: .seconds(4))
        return result
    }
    func deleteExact(_ request: ContainerizationHelperInstancePayload, context: RuntimeMutationContext) throws -> MutationResult {
        try change(request.resourceIdentifier, context: context, target: .missing, exact: request)
    }

    func probeExec(_ request: ContainerizationHelperExecProbeRequest) async throws -> ContainerizationHelperExecProbeResult {
        let target = request.target
        guard request.isValid, request.arguments == ["python3", "-B", "-c",
              "from urllib.request import urlopen; assert urlopen('http://127.0.0.1:8080/readyz', timeout=2).read() == b'ready\\n'"],
              let row = try verifiedRows()[target.resourceIdentifier], row.instance == target.runtimeInstanceUUID,
              row.owner == target.expectedOwnership, row.lifecycle == .running,
              let project = UUID(uuidString: row.owner.projectUUID) else { throw refusal }
        let port = try services.require(project: project, service: "web", port: 8080)
        let ready = try await DaemonClusterServiceSocket.checkRecordingReadiness(port: port, timeout: .seconds(min(2, request.timeoutSeconds)))
        try Task.checkCancellation()
        guard try verifiedRows()[target.resourceIdentifier] == row else { throw refusal }
        return .init(runtimeInstanceUUID: row.instance, exitCode: ready ? 0 : 1)
    }

    func observeAfterRunCreateDeadline(_ request: ContainerizationHelperRunCreateObservation) throws -> ContainerizationHelperObservation { throw refusal }
    func resourceUsage(_ request: ContainerizationHelperResourceRequest) throws -> ContainerizationHelperResourceUsage { throw refusal }
    func logs(_ request: ContainerizationHelperLogsRequest) throws -> ContainerizationHelperLogs { throw refusal }
    func restart(_ request: ContainerizationHelperMutationPayload, context: RuntimeMutationContext) throws -> MutationResult { throw refusal }
    func startToExit(_ request: ContainerizationHelperRunPayload, context: RuntimeMutationContext) throws -> RuntimeExitedInstance { throw refusal }
    func cancel(requestID: UUID) {}
    func shutdown() {}
}
#endif
