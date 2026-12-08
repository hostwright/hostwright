import Foundation

public struct ContainerizationHelperExecProbeRequest: Codable, Equatable, Sendable {
    package static let protocolBuild = "canonical-json-v1-exec-probe-v1"

    package static func isSupported(by snapshot: RuntimeCapabilitySnapshot) -> Bool {
        snapshot.descriptor.providerID == .appleContainerization && snapshot.descriptor.components.contains {
            $0.identifier == .containerizationHelperProtocolV1 &&
                $0.version == RuntimeProviderCapabilityContract.helperProtocolVersion && $0.build == protocolBuild
        }
    }

    public let target: ContainerizationHelperInstancePayload
    public let arguments: [String]
    public let timeoutSeconds: Int

    public init(target: ContainerizationHelperInstancePayload, arguments: [String], timeoutSeconds: Int) {
        self.target = target
        self.arguments = arguments
        self.timeoutSeconds = timeoutSeconds
    }

    package var isValid: Bool {
        RuntimeManagedResourceIdentity.isCurrentIdentifier(target.resourceIdentifier) &&
            target.expectedOwnership.providerID == .appleContainerization &&
            target.runtimeInstanceUUID != UUID(uuidString: target.expectedOwnership.resourceUUID) &&
            Self.validCommand(arguments, timeoutSeconds: timeoutSeconds)
    }

    package static func validCommand(_ arguments: [String], timeoutSeconds: Int) -> Bool {
        (1...128).contains(arguments.count) && (1...30).contains(timeoutSeconds) &&
            arguments.allSatisfy { !$0.isEmpty && !$0.contains("\0") && !$0.contains("\r") && !$0.contains("\n") } &&
            arguments.reduce(0, { $0 + $1.utf8.count }) <= 16 * 1_024
    }
}

public struct ContainerizationHelperExecProbeResult: Codable, Equatable, Sendable {
    public let runtimeInstanceUUID: UUID
    public let exitCode: Int32

    public init(runtimeInstanceUUID: UUID, exitCode: Int32) {
        self.runtimeInstanceUUID = runtimeInstanceUUID
        self.exitCode = exitCode
    }
}

extension ContainerizationHelperClient {
    public func probeExec(_ probe: ContainerizationHelperExecProbeRequest, expectedCapabilitySHA256: String) async throws -> Int32 {
        guard probe.isValid else { throw ContainerizationHelperClientError.invalidResponse }
        let snapshot = try await requireSnapshot()
        try RuntimeProviderSelector.requireFreshCapability(expectedSHA256: expectedCapabilitySHA256, currentSnapshot: snapshot)
        guard ContainerizationHelperExecProbeRequest.isSupported(by: snapshot) else {
            throw ContainerizationHelperClientError.invalidResponse
        }
        let result: ContainerizationHelperExecProbeResult = try await request(
            operation: .probeExec, capabilityDigest: snapshot.canonicalSHA256, mutationContext: nil,
            idempotencyKey: "probe-exec/\(UUID().uuidString.lowercased())", payload: probe,
            timeoutMilliseconds: Int64(probe.timeoutSeconds + 2) * 1_000)
        guard result.runtimeInstanceUUID == probe.target.runtimeInstanceUUID else { throw ContainerizationHelperClientError.responseMismatch }
        return result.exitCode
    }
}
