import Foundation
import HostwrightRuntime
import HostwrightState
import XCTest

actor RolloutNativeStopProbe {
    private struct Route: Decodable { let operation: ContainerizationHelperOperation }

    private let original: RuntimeInventoryContainer
    private let snapshot: RuntimeCapabilitySnapshot
    private let evidence: RuntimeLocalImageEvidence
    private let tagEvidence: RuntimeLocalImageEvidence?
    private let retirementOnly: Bool
    private var lifecycle: RuntimeInventoryLifecycleState = .running
    private var stoppedRequests: [ContainerizationHelperInstancePayload] = []
    private var candidate: RuntimeInventoryContainer?
    private var startedInstances: [UUID] = []
    private var createdResources: [String] = []
    private var retiredInstances: [UUID] = []
    private var probedInstances: [UUID] = []
    private var beforeCreate: (@Sendable () async throws -> Void)?

    init(
        container: RuntimeInventoryContainer, snapshot: RuntimeCapabilitySnapshot, evidence: RuntimeLocalImageEvidence,
        tagEvidence: RuntimeLocalImageEvidence? = nil, retirementOnly: Bool = false
    ) {
        original = container
        self.snapshot = snapshot
        self.evidence = evidence
        self.tagEvidence = tagEvidence
        self.retirementOnly = retirementOnly
    }

    func stops() -> [ContainerizationHelperInstancePayload] { stoppedRequests }
    func starts() -> [UUID] { startedInstances }
    func creates() -> [String] { createdResources }
    func deletes() -> [UUID] { retiredInstances }
    func probes() -> [UUID] { probedInstances }

    func inspectBeforeCreate(_ observe: @escaping @Sendable () async throws -> Void) {
        beforeCreate = observe
    }

    func exchange(_ frame: Data) async throws -> ContainerizationHelperTransportResponse {
        let payload = try ContainerizationHelperFraming.decodeSingleFrame(frame)
        let operation = try JSONDecoder().decode(Route.self, from: payload).operation
        switch operation {
        case .negotiate:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperEmptyPayload.self, from: payload)
            return try reply(request, result: snapshot)
        case .observePassive:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperEmptyPayload.self, from: payload)
            return try reply(request, result: ContainerizationHelperObservation(inventory: observedInventory()))
        case .logs:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperLogsRequest.self, from: payload)
            XCTAssertEqual(request.payload.resourceIdentifier, original.name)
            XCTAssertNil(request.mutationContext)
            return try reply(request, result: ContainerizationHelperLogs(resourceIdentifier: original.name,
                text: "web started\n", lineLimit: request.payload.lineLimit))
        case .probeExec:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperExecProbeRequest.self, from: payload)
            let target = request.payload.target
            let container = try XCTUnwrap(observedInventory().containers.first {
                $0.name == target.resourceIdentifier && UUID(uuidString: $0.runtimeID) == target.runtimeInstanceUUID
            })
            XCTAssertEqual(container.lifecycle, .running)
            XCTAssertEqual(container.ownership, target.expectedOwnership)
            XCTAssertEqual(request.payload.arguments, ["/bin/true"])
            XCTAssertNil(request.mutationContext)
            probedInstances.append(target.runtimeInstanceUUID)
            return try reply(request, result: ContainerizationHelperExecProbeResult(runtimeInstanceUUID: target.runtimeInstanceUUID, exitCode: 0))
        case .observe:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperObservePayload.self, from: payload)
            return try reply(request, result: ContainerizationHelperObservation(inventory: observedInventory()))
        case .localImageEvidence:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperImageRequest.self, from: payload)
            let image = [evidence, tagEvidence].compactMap { $0 }.first(where: { $0.reference == request.payload.reference })
            return try reply(request, result: ContainerizationHelperImageEvidence(XCTUnwrap(image)))
        case .create:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperCreatePayload.self, from: payload)
            let action = request.payload
            XCTAssertEqual(lifecycle, .stopped)
            XCTAssertNil(candidate)
            if let observe = beforeCreate {
                beforeCreate = nil
                try await observe()
            }
            let labels = Dictionary(uniqueKeysWithValues: action.labels.map { ($0.key, $0.value) })
            let ownership = try XCTUnwrap(RuntimeManagedResourceIdentity.ownershipEvidence(from: labels, expectedProviderID: .appleContainerization))
            candidate = RuntimeInventoryContainer(runtimeID: UUID().uuidString.lowercased(), name: action.resourceIdentifier,
                imageID: action.image.variantDigest, imageReference: action.image.reference, lifecycle: .stopped,
                health: .init(availability: .unsupported), labels: action.labels, ownership: ownership,
                initConfiguration: original.initConfiguration, ports: [], mounts: [], networks: [], services: [])
            createdResources.append(action.resourceUUID)
            return try reply(request, result: ContainerizationHelperMutationResult(resourceIdentifier: action.resourceIdentifier,
                lifecycle: .stopped, verified: true), loseReply: true)
        case .startExact:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperInstancePayload.self, from: payload)
            let original = try XCTUnwrap(candidate)
            XCTAssertEqual(original.lifecycle, .stopped)
            XCTAssertEqual(request.payload.runtimeInstanceUUID, UUID(uuidString: original.runtimeID))
            XCTAssertEqual(request.payload.expectedOwnership, original.ownership)
            try request.payload.requireMatching(XCTUnwrap(request.mutationContext))
            candidate = RuntimeInventoryContainer(runtimeID: original.runtimeID, name: original.name,
                imageID: original.imageID, imageReference: original.imageReference, lifecycle: .running,
                health: original.health, labels: original.labels, ownership: original.ownership,
                initConfiguration: original.initConfiguration, ports: [], mounts: [], networks: [], services: [])
            startedInstances.append(request.payload.runtimeInstanceUUID)
            return try reply(request, result: ContainerizationHelperMutationResult(resourceIdentifier: original.name,
                lifecycle: .running, verified: true), loseReply: true)
        case .deleteExact:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperInstancePayload.self, from: payload)
            XCTAssertEqual(request.payload.resourceIdentifier, original.name)
            XCTAssertEqual(request.payload.runtimeInstanceUUID, UUID(uuidString: original.runtimeID))
            XCTAssertEqual(request.payload.expectedOwnership, original.ownership)
            XCTAssertEqual(lifecycle, .stopped)
            if !retirementOnly { XCTAssertEqual(candidate?.lifecycle, .running) }
            try request.payload.requireMatching(XCTUnwrap(request.mutationContext))
            retiredInstances.append(request.payload.runtimeInstanceUUID)
            return try reply(request, result: ContainerizationHelperMutationResult(resourceIdentifier: original.name, lifecycle: .missing,
                verified: true), loseReply: true)
        case .stop:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperMutationPayload.self, from: payload)
            let owner = try XCTUnwrap(original.ownership)
            let instance = try XCTUnwrap(UUID(uuidString: original.runtimeID))
            XCTAssertTrue(retirementOnly)
            XCTAssertEqual(lifecycle, .running)
            XCTAssertEqual(request.payload.resourceIdentifier, original.name)
            XCTAssertEqual(request.payload.expectedOwnership, owner)
            XCTAssertEqual(request.payload.stopWitness, try RuntimeStopWitness(runtimeInstanceID: original.runtimeID,
                sourceFencingToken: owner.fencingToken))
            XCTAssertNotEqual(request.mutationContext?.fencingToken, owner.fencingToken)
            stoppedRequests.append(.init(resourceIdentifier: original.name, runtimeInstanceUUID: instance, expectedOwnership: owner))
            lifecycle = .stopped
            return try reply(request, result: ContainerizationHelperMutationResult(resourceIdentifier: original.name,
                lifecycle: .stopped, verified: true))
        case .stopExact:
            let request = try ContainerizationHelperCanonicalJSON.decodeRequest(ContainerizationHelperInstancePayload.self, from: payload)
            XCTAssertEqual(request.payload.resourceIdentifier, original.name)
            XCTAssertEqual(request.payload.runtimeInstanceUUID, UUID(uuidString: original.runtimeID))
            XCTAssertEqual(request.payload.expectedOwnership, original.ownership)
            XCTAssertEqual(lifecycle, .running)
            try request.payload.requireMatching(XCTUnwrap(request.mutationContext))
            stoppedRequests.append(request.payload)
            lifecycle = .stopped
            return try reply(request, result: ContainerizationHelperMutationResult(resourceIdentifier: original.name, lifecycle: .stopped,
                verified: true), loseReply: true)
        default:
            XCTFail("The native stop used unexpected helper operation \(operation).")
            throw ClusterAssignmentStateError.invalidBinding
        }
    }

    func replaceCandidateInstance() throws {
        let current = try XCTUnwrap(candidate)
        candidate = RuntimeInventoryContainer(runtimeID: UUID().uuidString.lowercased(), name: current.name,
            imageID: current.imageID, imageReference: current.imageReference, lifecycle: current.lifecycle,
            health: current.health, labels: current.labels, ownership: current.ownership, initConfiguration: current.initConfiguration,
            ports: current.ports, mounts: current.mounts, networks: current.networks, services: current.services)
    }

    private func observedInventory() throws -> RuntimeInventory {
        let observed = RuntimeInventoryContainer(
            runtimeID: original.runtimeID, name: original.name, imageReference: original.imageReference,
            lifecycle: lifecycle, health: original.health, labels: original.labels, ownership: original.ownership,
            initConfiguration: original.initConfiguration, ports: original.ports, mounts: original.mounts,
            networks: original.networks, services: original.services
        )
        let machine = RuntimeInventoryMachine(state: .running, operatingSystem: "macOS 26", architecture: "arm64",
            runtimeVersion: "1.1.0", services: [])
        let predecessors = retiredInstances.isEmpty ? [observed] : []
        let containers = predecessors + [candidate].compactMap { $0 }
        return try RuntimeInventoryBuilder.build(machine: machine, containers: containers, images: [], networks: [], volumes: [])
    }

    private func reply<Payload: Codable & Sendable, Result: Codable & Sendable>(
        _ request: ContainerizationHelperRequest<Payload>, result: Result, loseReply: Bool = false
    ) throws -> ContainerizationHelperTransportResponse {
        let envelope = ContainerizationHelperResultEnvelope(requestID: loseReply ? UUID() : request.requestID,
            operation: request.operation, result: result)
        return .init(frame: try ContainerizationHelperFraming.frame(ContainerizationHelperCanonicalJSON.encode(envelope)), peerProcessID: 7)
    }
}
