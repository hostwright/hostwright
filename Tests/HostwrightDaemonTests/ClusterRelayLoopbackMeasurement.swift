import CryptoKit
import Darwin
import Foundation
import HostwrightCluster
@testable import HostwrightDaemon
import XCTest

final class ClusterRelayLoopbackMeasurement: Sendable {
    private static let connections = 3
    static let streams = connections + 3
    static let servicePort: UInt16 = 8082

    let probePort: UInt16
    private let probe: Process
    private let script: URL
    private let output: String
    private let artifactSHA256: String

    private init(probe: Process, port: UInt16, script: URL, output: String, artifactSHA256: String) {
        self.probe = probe
        probePort = port
        self.script = script
        self.output = output
        self.artifactSHA256 = artifactSHA256
    }

    deinit { if probe.isRunning { probe.terminate() } }

    static func start(in root: URL, testBundle: Bundle) async throws -> ClusterRelayLoopbackMeasurement? {
        guard let output = ProcessInfo.processInfo.environment["HOSTWRIGHT_LOOPBACK_MEASUREMENT_REPORT"],
              !output.isEmpty else { return nil }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/qualification/cluster-network-measurement.py")
        let artifact = try XCTUnwrap(testBundle.executableURL)
        let binary = try FileHandle(forReadingFrom: artifact)
        defer { try? binary.close() }
        var digest = SHA256()
        while let block = try binary.read(upToCount: 1_048_576), !block.isEmpty { digest.update(data: block) }

        let portFile = root.appendingPathComponent("probe-port")
        let probe = try launch(["-c", probeProgram, script.path, portFile.path, String(2 * streams)])
        do {
            let port = try await withQUICTimeout(.seconds(10)) {
                while probe.isRunning {
                    try Task.checkCancellation()
                    if let text = try? String(contentsOf: portFile, encoding: .utf8), let port = UInt16(text), port > 0 {
                        return port
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw POSIXError(.ECONNREFUSED)
            }
            return .init(probe: probe, port: port, script: script, output: output,
                         artifactSHA256: digest.finalize().map { String(format: "%02x", $0) }.joined())
        } catch {
            if probe.isRunning { probe.terminate() }
            throw error
        }
    }

    func run(open: @escaping @Sendable () async throws -> ClusterQUICStream) async throws {
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(listener) }
        let relayPort = try Self.listenOnLoopback(listener)
        let client = try Self.launch([
            script.path, "measure", "--direct", "127.0.0.1:\(probePort)", "--relayed", "127.0.0.1:\(relayPort)",
            "--tier", "loopback", "--artifact-sha256", artifactSHA256, "--samples", "5", "--bytes", "131073",
            "--connections", String(Self.connections), "--duration", "25", "--timeout", "8", "--output", output,
        ])
        defer { if client.isRunning { client.terminate() } }
        try await withQUICTimeout(.seconds(28)) {
            for _ in 0..<Self.streams {
                let descriptor = try await Self.accept(listener)
                defer { Darwin.close(descriptor) }
                let socket = try DaemonClusterServiceSocket.duplicateAcceptedSocket(descriptor)
                let stream = try await open()
                defer { stream.cancel() }
                try await socket.forward(stream: stream) { try Task.checkCancellation() }
            }
        }
        try await Self.waitForSuccess(client)
        try await Self.waitForSuccess(probe)
    }

    private static func listenOnLoopback(_ descriptor: Int32) throws -> UInt16 {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound, listen(descriptor, 8) == 0, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw POSIXError(.EIO) }
        return UInt16(bigEndian: address.sin_port)
    }

    private static func accept(_ listener: Int32) async throws -> Int32 {
        while true {
            try Task.checkCancellation()
            let descriptor = Darwin.accept(listener, nil, nil)
            if descriptor >= 0 { return descriptor }
            if errno == EINTR { continue }
            guard errno == EAGAIN || errno == EWOULDBLOCK else { throw POSIXError(.EIO) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func launch(_ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3"] + arguments
        try process.run()
        return process
    }

    private static func waitForSuccess(_ process: Process) async throws {
        try await withQUICTimeout(.seconds(3)) {
            while process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(process.terminationStatus, 0)
        }
    }

    private static let probeProgram = """
        from pathlib import Path
        import runpy, secrets, socket, sys, time

        serve_connection = runpy.run_path(sys.argv[1])["serve_connection"]
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(8)
            listener.settimeout(35)
            Path(sys.argv[2]).write_text(str(listener.getsockname()[1]))
            probe = secrets.token_bytes(16)
            for _ in range(int(sys.argv[3])):
                peer, _ = listener.accept()
                with peer:
                    serve_connection(peer, time.monotonic() + 8, probe)
        """
}
