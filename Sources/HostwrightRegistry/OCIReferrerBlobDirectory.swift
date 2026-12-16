import Darwin
import Foundation

/// Only descriptor digests select staged blobs. Indexes and manifests must
/// still come from authenticated registry discovery and fetch.
final class OCIReferrerBlobDirectory {
    private let directory: Int32

    init(path: String) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path == path else {
            throw OCIReferrerRegistryError.invalidRequest
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw OCIReferrerRegistryError.invalidRequest }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw OCIReferrerRegistryError.invalidRequest
        }
        directory = fd
    }

    deinit { close(directory) }

    func read(_ descriptor: OCIContentDescriptor) throws -> Data {
        let digest = try OCIContentDigest(descriptor.digest.canonicalValue)
        guard (0...OCIReferrerLimits.maximumObjectBytes).contains(descriptor.size) else {
            throw OCIReferrerRegistryError.limitExceeded
        }
        let fd = openat(directory, digest.encoded, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw OCIReferrerRegistryError.invalidRequest }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw OCIReferrerRegistryError.invalidRequest
        }
        guard info.st_size == descriptor.size else { throw OCIReferrerRegistryError.digestMismatch }
        do {
            return try file.read(upToCount: descriptor.size + 1) ?? Data()
        } catch {
            throw OCIReferrerRegistryError.invalidResponse
        }
    }
}
