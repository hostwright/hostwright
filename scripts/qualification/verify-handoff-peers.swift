// Compile with NetworkHelperSecurity.swift from the checkout under test.
// This probe opens only the two private Unix sockets. It sends no requests.
import Darwin
import Foundation

@main
enum VerifyHandoffPeers {
    enum Failure: Error {
        case arguments, unsafeSocket, connectFailed, unexpectedExecutable
    }

    static func main() {
        do {
            let args = CommandLine.arguments
            guard args.count == 5, args[1].hasPrefix("/"), args[2].hasPrefix("/"),
                  let daemon = pid_t(args[3]), let helper = pid_t(args[4]),
                  daemon > 0, helper > 0, daemon != helper else { throw Failure.arguments }
            let prefix = URL(fileURLWithPath: args[1]).appendingPathComponent("bin")
            let directory = URL(fileURLWithPath: args[2])
            try check(directory, "handoff.sock", process: daemon, prefix: prefix, name: "hostwrightd")
            try check(directory, "network-helper.sock", process: helper, prefix: prefix,
                      name: NetworkHelperCodeIdentityPolicy.helperIdentifier)
            print("Verified daemon and network helper identities on both private sockets.")
        } catch {
            FileHandle.standardError.write(Data("Handoff identity check failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func check(_ directory: URL, _ socketName: String, process: pid_t, prefix: URL, name: String) throws {
        let path = directory.appendingPathComponent(socketName).path
        var info = stat()
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK,
              info.st_mode & 0o777 == 0o600, info.st_uid == geteuid(),
              bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.unsafeSocket }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.connectFailed }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw Failure.connectFailed }
        if name == "hostwrightd" {
            let peer = try NetworkHelperPeerSecurity.validateSameUser(connectionDescriptor: fd)
            guard peer == process else { throw NetworkHelperCodeIdentityError.processMismatch }
            try NetworkHelperPeerSecurity.validateLiveProcess(processID: peer, allowedIdentifiers: [name])
        } else {
            try NetworkHelperServerPeerAuthenticator.production().validate(
                connectionDescriptor: fd, expectedProcessID: process
            )
        }
        let executable = prefix.appendingPathComponent(name)
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(process, &buffer, UInt32(buffer.count)) > 0,
              String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                == executable.path else { throw Failure.unexpectedExecutable }
        try NetworkHelperPeerSecurity.validateStaticCode(executableURL: executable, expectedIdentifier: name)
    }
}
