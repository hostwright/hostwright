import Darwin
import Foundation
import XCTest

enum CoreDNSReloadQualification {
    static func run(
        binary: String, localOnly: String, withGateway: String, name: String, local: Set<String>, routed: Set<String>
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-coredns-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let corefile = directory.appendingPathComponent("Corefile")
        let port = try availablePort()
        func write(_ projection: String) throws {
            let configuration = projection.replacingOccurrences(of: ":53 {\n", with: ":\(port) {\n    bind 127.0.0.1\n")
            try configuration.write(to: corefile, atomically: true, encoding: .utf8)
        }
        try write(localOnly)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: binary)
        server.arguments = ["-conf", corefile.path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }

        let startup = ContinuousClock.now + .seconds(6)
        while (try? query(name, port: port, tcp: false)) != local {
            guard server.isRunning, ContinuousClock.now < startup else {
                return XCTFail("CoreDNS did not serve the generated configuration on the loopback port.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        var successfulQueries = 0
        for turn in 0..<6 {
            let expected = turn.isMultiple(of: 2) ? routed : local
            try write(turn.isMultiple(of: 2) ? withGateway : localOnly)
            let deadline = ContinuousClock.now + .seconds(10)
            var seen: Set<Bool> = []
            repeat {
                for tcp in [false, true] {
                    let response = try query(name, port: port, tcp: tcp)
                    XCTAssertTrue(response == local || response == routed, "Unexpected RRset during reload: \(response)")
                    successfulQueries += 1
                    if response == expected { seen.insert(tcp) }
                }
                if seen.count == 2 { break }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            XCTAssertEqual(seen.count, 2, "Both transports must observe the new endpoint set.")
        }
        print("CoreDNS reload qualification: \(successfulQueries) UDP and TCP queries over six observed reloads")
    }

    private static func query(_ name: String, port: UInt16, tcp: Bool) throws -> Set<String> {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/dig")
        process.arguments = ["@127.0.0.1", "-p", String(port), name, "A", "+short", "+time=1", "+tries=1"]
            + (tcp ? ["+tcp"] : [])
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw POSIXError(.ETIMEDOUT) }
        return Set(String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static func availablePort() throws -> UInt16 {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                guard Darwin.bind(descriptor, socketAddress, size) == 0,
                      Darwin.getsockname(descriptor, socketAddress, &size) == 0 else { throw POSIXError(.EIO) }
            }
        }
        return UInt16(bigEndian: address.sin_port)
    }
}
