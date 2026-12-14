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
        var negativePort = try availablePort()
        while negativePort == port { negativePort = try availablePort() }
        func write(_ projection: String) throws {
            let configuration = projection.replacingOccurrences(of: ":53 {\n", with: ":\(port) {\n    bind 127.0.0.1\n")
            try configuration.replacingOccurrences(of: ":1053", with: ":\(negativePort)")
                .write(to: corefile, atomically: true, encoding: .utf8)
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

        try await exercise(address: "127.0.0.1", port: port, name: name, local: local, routed: routed,
                           running: { server.isRunning }, publish: { try write($0 ? withGateway : localOnly) })
    }

    static func exercise(
        address: String, port: UInt16, name: String, local: Set<String>, routed: Set<String>,
        remoteName: String? = nil, running: () -> Bool, publish: (Bool) throws -> Void
    ) async throws {
        let startup = ContinuousClock.now + .seconds(6)
        while (try? query(name, address: address, port: port, tcp: false)) != local {
            guard running(), ContinuousClock.now < startup else {
                return XCTFail("CoreDNS did not serve the generated configuration at the selected address.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        var successfulQueries = 0
        for turn in 0..<6 {
            let publishing = turn.isMultiple(of: 2)
            let expected = publishing ? routed : local
            try publish(publishing)
            let deadline = ContinuousClock.now + .seconds(10)
            var seen: Set<Bool> = []
            repeat {
                for tcp in [false, true] {
                    let response = try query(name, address: address, port: port, tcp: tcp)
                    XCTAssertTrue(response == local || response == routed, "Unexpected RRset during reload: \(response)")
                    successfulQueries += 1
                    guard response == expected else { continue }
                    if let remoteName {
                        let remote = try query(remoteName, address: address, port: port, tcp: tcp)
                        successfulQueries += 1
                        let gateway = routed.subtracting(local)
                        XCTAssertTrue(remote.isEmpty || remote == gateway, "Unexpected remote address: \(remote)")
                        guard remote == (publishing ? gateway : []) else { continue }
                    }
                    seen.insert(tcp)
                }
                if seen.count == 2 { break }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            XCTAssertEqual(seen.count, 2, "Both transports must observe the new endpoint set.")
        }
        print("CoreDNS reload qualification: \(successfulQueries) UDP and TCP queries over six observed reloads")
    }

    private static func query(_ name: String, address: String, port: UInt16, tcp: Bool) throws -> Set<String> {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/dig")
        process.arguments = ["@" + address, "-p", String(port), name, "A", "+noall", "+comments", "+answer", "+time=1", "+tries=1"]
            + (tcp ? ["+tcp"] : ["+notcp", "+ignore"])
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw POSIXError(.ETIMEDOUT) }
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        let header = try XCTUnwrap(lines.first { $0.hasPrefix(";; ->>HEADER<<-") })
        guard header.contains("status: NOERROR,") || header.contains("status: NXDOMAIN,") else {
            XCTFail("DNS error: \(header)")
            throw POSIXError(.EPROTO)
        }
        var answers: Set<String> = []
        for line in lines where !line.hasPrefix(";") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 5, fields[0] == name, fields[2] == "IN", fields[3] == "A",
                  header.contains("status: NOERROR,") else { throw POSIXError(.EPROTO) }
            answers.insert(String(fields[4]))
        }
        guard !answers.isEmpty || header.contains("status: NXDOMAIN,") else {
            XCTFail("Expected explicit NXDOMAIN for the withdrawn name: \(header)")
            throw POSIXError(.EPROTO)
        }
        return answers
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
