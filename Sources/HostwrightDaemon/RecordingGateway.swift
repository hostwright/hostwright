#if HOSTWRIGHT_TEST_RUNTIME
import Darwin
import Dispatch
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightDaemonCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState
import Synchronization

extension RecordingServiceMap.Entry {
    func approvedDestination(for assignment: ClusterAcceptedAssignment, in placement: ClusterPlacementMap) -> UUID? {
        let node = destinationNodeUUID ?? assignment.controlNodeUUID
        let replicas = placement.replicas.filter { $0.serviceName == service }
        guard projectUUID == assignment.binding.projectUUID, node != assignment.nodeUUID,
              !replicas.isEmpty, replicas.allSatisfy({ $0.nodeUUID == node }) else { return nil }
        return node
    }
}

extension HostwrightTestRecordingRuntime: RecordingGatewayProviding {
    nonisolated func approvesOutbound(
        assignment: ClusterAcceptedAssignment, manifest: HostwrightManifest, services: Set<String>
    ) -> Bool {
        guard let outbound, manifest.ingress.isEmpty,
              let placement = try? ClusterSupersededStopPlan.placementMap(assignment.inputs, project: assignment.binding.projectUUID)
        else { return false }
        let entries = outbound.entries
        guard entries.allSatisfy({ $0.approvedDestination(for: assignment, in: placement) != nil }),
              Set(entries.map(\.service)) == services else { return false }
        for service in manifest.services where services.contains(service.name) {
            let ranges = ClusterGatewayPlacementValidation.gatewayTCPPortRanges(for: service)
            guard let ports = ClusterGatewayPlacementValidation.gatewayTCPPorts(in: ranges, upTo: entries.count),
                  Set(ports) == Set(entries.filter { $0.service == service.name }.map { Int($0.port) }) else { return false }
        }
        return true
    }
}

/// The VM supplies its own private IPv4 address and a project-scoped resolver.
/// No interface, system DNS setting or helper reservation is changed here.
struct RecordingGateway: Sendable {
    typealias Entry = RecordingServiceMap.Entry
    let address: String
    let entries: [Entry]
    let hosts: URL

    static func load(home: URL, address: String?, inbound: RecordingServiceMap) throws -> Self? {
        let entries = try RecordingServiceMap.load(home: home, outbound: true).approved
        guard !entries.isEmpty else { return nil }
        guard let address, address == "127.0.0.1" || privateAddress(address),
              entries.count <= 8, Set(entries.map(\.projectUUID)).count == 1,
              Set(entries.map(\.port)).isDisjoint(with: inbound.approved.flatMap { [$0.port, $0.destination] }) else {
            throw DaemonError.invalidConfiguration("The recording gateway requires a private worker address and distinct ports for one project.")
        }
        // Fail startup on unavailable ports. Rebind only while the exact destination is ready.
        for entry in entries { _ = try Listener(address: address, port: entry.port) }
        let hosts = home.appendingPathComponent("stand-in-ready.hosts")
        try checkHostsFile(hosts)
        return Self(address: address, entries: entries, hosts: hosts)
    }

    static func privateAddress(_ address: String) -> Bool {
        var ip = in_addr()
        guard !address.utf8.contains(0), inet_pton(AF_INET, address, &ip) == 1 else { return false }
        let host = UInt32(bigEndian: ip.s_addr)
        return host >> 24 == 10 || host >> 20 == 0xac1 || host >> 16 == 0xc0a8
    }

    private static let header = "# Hostwright recording gateway v1\n"

    private static func checkHostsFile(_ file: URL) throws {
        var info = stat()
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT { return }
        guard descriptor >= 0 else { throw DaemonError.invalidConfiguration("Cannot open the recording gateway hosts file.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size <= 4096, try handle.read(upToCount: header.utf8.count) == Data(header.utf8) else {
            throw DaemonError.invalidConfiguration("Unexpected recording gateway hosts file.")
        }
    }

    /// CoreDNS reads this file inside the private VM. Never publish a partial multi-port service.
    private func publish(_ ready: Set<UInt16>) throws {
        let byName = Dictionary(grouping: entries, by: \.service)
        var text = Self.header
        for name in byName.keys.sorted() {
            guard let routes = byName[name], let project = routes.first?.projectUUID,
                  routes.allSatisfy({ ready.contains($0.port) }) else { continue }
            text += "\(address) \(name) \(name).\(project.uuidString.lowercased()).hostwright.internal\n"
        }
        try Self.checkHostsFile(hosts)
        try Data(text.utf8).write(to: hosts, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hosts.path)
    }

    private final class ReadyPorts: Sendable {
        let ports = Mutex(Set<UInt16>())
    }

    func run(_ gateway: DaemonClusterWorkerGateway) async {
        let ready = ReadyPorts()
        do { try publish([]) } catch { return }
        defer { try? publish([]) }
        await withDiscardingTaskGroup { group in
            for entry in entries {
                group.addTask {
                    while !Task.isCancelled {
                        do {
                            let route = try gateway.recordingRoute(entry)
                            let listener = try Listener(address: address, port: entry.port)
                            try route.authorize()
                            defer {
                                ready.ports.withLock {
                                    $0.remove(entry.port)
                                    try? publish($0)
                                }
                            }
                            try ready.ports.withLock {
                                $0.insert(entry.port)
                                try publish($0)
                            }
                            try await listener.serve(route)
                        } catch {
                            do { try await Task.sleep(for: .milliseconds(500)) }
                            catch { return }
                        }
                    }
                }
            }
        }
    }

    final class Listener: Sendable {
        private let fd: Int32
        private let local: in_addr
        private let loopback: UInt32

        init(address: String, port: UInt16) throws {
            var endpoint = sockaddr_in()
            endpoint.sin_family = sa_family_t(AF_INET)
            endpoint.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            endpoint.sin_port = port.bigEndian
            var index = if_nametoindex("lo0")
            guard index != 0, inet_pton(AF_INET, address, &endpoint.sin_addr) == 1 else { throw POSIXError(.EINVAL) }
            let socket = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard socket >= 0 else { throw POSIXError(.EIO) }
            var reuse: Int32 = 1
            let bound = withUnsafePointer(to: &endpoint) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    fcntl(socket, F_SETFD, FD_CLOEXEC) == 0 && fcntl(socket, F_SETFL, O_NONBLOCK) == 0 &&
                    setsockopt(socket, IPPROTO_IP, IP_BOUND_IF, &index, 4) == 0 &&
                    setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &reuse, 4) == 0 &&
                    Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 &&
                    Darwin.listen(socket, 4) == 0
                }
            }
            guard bound else {
                Darwin.close(socket)
                throw DaemonError.invalidConfiguration("Cannot reserve a VM-local recording gateway port.")
            }
            fd = socket
            local = endpoint.sin_addr
            loopback = index
        }

        deinit { Darwin.close(fd) }

        func accept() throws -> DaemonClusterServiceSocket? {
            var client = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let peer = withUnsafeMutablePointer(to: &client) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(fd, $0, &size) }
            }
            guard peer >= 0 else {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return nil }
                throw POSIXError(.EIO)
            }
            defer { Darwin.close(peer) }
            var index: UInt32 = 0
            var count = socklen_t(MemoryLayout<UInt32>.size)
            guard client.sin_family == AF_INET, client.sin_addr.s_addr == local.s_addr,
                  getsockopt(peer, IPPROTO_IP, IP_BOUND_IF, &index, &count) == 0,
                  index == loopback else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            return try DaemonClusterServiceSocket.duplicateAcceptedSocket(peer)
        }

        func serve(_ route: Route) async throws {
            // A single bounded probe at a time per approved service port.
            while true {
                try Task.checkCancellation()
                try route.authorize()
                if let socket = try accept() {
                    try await withQUICTimeout(.seconds(15)) { try await route.forward(socket) }
                } else {
                    do {
                        try await withQUICTimeout(.seconds(1)) {
                            try await DaemonClusterServiceSocket.waitForSocket(
                                DispatchSource.makeReadSource(fileDescriptor: self.fd, queue: .global()))
                        }
                    } catch ClusterQUICLinkError.timedOut {
                        // Recheck the assignment and the live readiness lease while idle.
                        continue
                    }
                }
            }
        }
    }

    struct Route: Sendable {
        let authorize: @Sendable () throws -> Void
        let forward: @Sendable (DaemonClusterServiceSocket) async throws -> Void
    }
}
#endif
