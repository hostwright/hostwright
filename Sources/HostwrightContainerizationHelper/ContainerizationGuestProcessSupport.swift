import Containerization
import ContainerizationOCI
import Foundation
import HostwrightRuntime

struct GuestPolicyLoaderResponse: Decodable {
    struct Failure: Decodable {
        let code: String
        let message: String
    }

    let schema: Int
    let operation: ContainerizationGuestNetworkPolicyLoaderOperation
    let status: String
    let policyDigest: String?
    let generation: Int?
    let ruleCount: Int?
    let error: Failure?
}

final class GuestPolicyBoundedBufferWriter:
    Writer,
    @unchecked Sendable
{
    private let maximumBytes: Int
    private let lock = NSLock()
    private var storage = Data()
    private var exceededLimit = false

    init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
    }

    func write(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        let remaining = max(0, maximumBytes - storage.count)
        if data.count > remaining {
            exceededLimit = true
        }
        storage.append(data.prefix(remaining))
    }

    func close() throws {}

    func snapshot() -> (data: Data, exceededLimit: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (storage, exceededLimit)
    }
}

func runContainerizationWorkloadProbe(
    container: LinuxContainer, arguments: [String], workingDirectory: String?, username: String?, timeoutSeconds: Int64
) async throws -> Int32 {
    let process = try await container.exec("hostwright-probe-\(UUID().uuidString.lowercased())") { configuration in
        configuration.arguments = arguments
        configuration.workingDirectory = workingDirectory ?? "/"
        if let user = username { configuration.user = User(username: user) }
        configuration.noNewPrivileges = true
        configuration.capabilities = Containerization.LinuxCapabilities()
    }
    do {
        try Task.checkCancellation()
        try await process.start()
        let status = try await process.wait(timeoutInSeconds: timeoutSeconds)
        try await process.delete()
        try Task.checkCancellation()
        return status.exitCode
    } catch {
        try? await process.kill(Signal.kill)
        try? await process.delete()
        throw error
    }
}
