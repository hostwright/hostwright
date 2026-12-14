import Darwin
import Foundation
import HostwrightNetworking
import XCTest

enum CoreDNSContainerReload {
    private struct Instance: Decodable {
        struct Configuration: Decodable {
            struct Image: Decodable { let reference: String }
            let image: Image
            let labels: [String: String]
        }
        struct Status: Decodable {
            struct Network: Decodable { let ipv4Address: String }
            let networks: [Network]?
            let startedDate: String?
            let state: String
        }
        let id: String
        let configuration: Configuration
        let status: Status
    }

    private static func command(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/local/bin/container")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
        return data
    }

    static func run(
        localOnly: String, withGateway: String, name: String, remoteName: String, local: Set<String>, routed: Set<String>
    ) async throws {
        let token = UUID().uuidString.lowercased()
        let id = "hw-dns-reload-" + token
        let label = "dev.hostwright.test-reload"
        let image = CoreDNSInfrastructureImage.immutableLinuxARM64Reference
        let files = FileManager.default
        let directory = files.homeDirectoryForCurrentUser.appendingPathComponent(id)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let corefile = directory.appendingPathComponent("Corefile")
        func write(_ text: String) throws {
            try text.write(to: corefile, atomically: true, encoding: .utf8)
        }
        func owned() throws -> Instance {
            let result = try JSONDecoder().decode([Instance].self, from: command(["inspect", id]))
            guard result.count == 1, let instance = result.first, instance.id == id,
                  instance.configuration.labels[label] == token, instance.configuration.image.reference == image
            else { throw POSIXError(.EPERM) }
            return instance
        }
        try write(localOnly)
        print("CoreDNS container reload: \(id) \(image)")
        let run = [
            "run", "--detach", "--name", id, "--label", label + "=" + token,
            "--cpus", "1", "--memory", "256M", "--volume", directory.path + ":/etc/coredns:ro",
            image, "-conf", "/etc/coredns/Corefile"
        ]
        defer {
            do {
                if try owned().status.state == "running" { _ = try command(["stop", id]) }
                guard try owned().status.state == "stopped" else { throw POSIXError(.EBUSY) }
                _ = try command(["delete", id])
            } catch { XCTFail("Could not clean up \(id): \(error)") }
        }
        _ = try command(run)
        let initial = try owned().status
        let start = try XCTUnwrap(initial.startedDate)
        let cidr = try XCTUnwrap(initial.networks?.first?.ipv4Address)
        let address = String(cidr.prefix { $0 != "/" })
        var ipv4 = in_addr()
        guard initial.state == "running", inet_pton(AF_INET, address, &ipv4) == 1 else { throw POSIXError(.EINVAL) }
        try await CoreDNSReloadQualification.exercise(
            address: address, port: 53, name: name, local: local, routed: routed,
            remoteName: remoteName, running: { (try? owned().status.state) == "running" },
            publish: { try write($0 ? withGateway : localOnly) }
        )
        let final = try owned().status
        XCTAssertEqual(final.state, "running")
        XCTAssertEqual(final.startedDate, start, "Reload must preserve the original container lifetime.")
    }
}
