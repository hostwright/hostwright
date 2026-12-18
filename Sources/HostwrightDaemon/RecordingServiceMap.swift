#if HOSTWRIGHT_TEST_RUNTIME
import Darwin
import Foundation
import HostwrightCluster
import HostwrightDaemonCore

/// Local operator approval is separate from the placement and manifest checks on the incoming stream.
struct RecordingServiceMap: Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let projectUUID: UUID
        let service: String
        let port: UInt16
        var localPort: UInt16? = nil
        var destinationNodeUUID: UUID? = nil
        var destination: UInt16 { localPort ?? port }
    }

    static let filename = "stand-in-services.json"
    private var entries: [UInt16: Entry] = [:]

    var approved: [Entry] { entries.values.sorted { $0.port < $1.port } }

    static func load(home: URL, outbound: Bool = false) throws -> Self {
        let filename = outbound ? "stand-in-gateway.json" : Self.filename
        let fd = open(home.appendingPathComponent(filename).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        let invalid = DaemonError.invalidConfiguration("Invalid private recording service map.")
        guard fd >= 0 else {
            if errno == ENOENT { return Self() }
            throw invalid
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let limit = 16 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0,
              info.st_size > 0, info.st_size <= limit,
              let data = try file.read(upToCount: limit + 1), data.count == info.st_size,
              let objects = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              objects.allSatisfy({
                  Set($0.keys) == ["projectUUID", "service", "port"] ||
                      (outbound && Set($0.keys) == ["projectUUID", "service", "port", "destinationNodeUUID"] &&
                          !($0["destinationNodeUUID"] is NSNull)) ||
                      (!outbound && Set($0.keys) == ["projectUUID", "service", "port", "localPort"] &&
                          !($0["localPort"] is NSNull))
              }),
              let rows = try? JSONDecoder().decode([Entry].self, from: data), rows.count <= 64 else { throw invalid }
        var map = Self()
        for row in rows {
            guard row.port >= 1024, row.destination >= 1024,
                  !map.entries.values.contains(where: { $0.destination == row.destination }),
                  row.service.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil,
                  map.entries.updateValue(row, forKey: row.port) == nil else { throw invalid }
        }
        return map
    }

    @discardableResult
    func require(project: UUID, service: String, port: UInt16) throws -> UInt16 {
        guard let entry = entries[port], entry.projectUUID == project, entry.service == service else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        return entry.destination
    }
}
#endif
