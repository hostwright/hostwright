import CryptoKit
import Darwin
import Foundation

final class ClusterCertificateLifecycleFileStore: @unchecked Sendable {
    private struct Envelope: Codable, Equatable {
        let format: String
        let payload: Data
        let payloadSHA256: String
    }

    private static let metadataName = "certificate-lifecycle.json"
    private static let journalName = "certificate-lifecycle-journal.json"
    private static let lockName = ".certificate-lifecycle.lock"
    private let rootURL: URL
    private let rootDevice: dev_t
    private let rootInode: ino_t

    init(rootURL: URL, createIfMissing: Bool = true) throws {
        guard rootURL.path.hasPrefix("/") else {
            throw ClusterCertificateLifecycleError.invalidConfiguration(
                "metadata root must be absolute"
            )
        }
        let standardized = rootURL.standardizedFileURL
        var metadata = stat()
        if lstat(standardized.path, &metadata) != 0 {
            guard errno == ENOENT else {
                throw Self.persistence("metadata root could not be inspected")
            }
            guard createIfMissing else { throw ClusterCertificateLifecycleError.notBootstrapped }
            do {
                try FileManager.default.createDirectory(
                    at: standardized,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: 0o700)]
                )
            } catch {
                throw Self.persistence("metadata root could not be created")
            }
            guard chmod(standardized.path, 0o700) == 0,
                  lstat(standardized.path, &metadata) == 0 else {
                throw Self.persistence("metadata root permissions could not be set")
            }
        }
        guard metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == getuid(),
              metadata.st_mode & 0o077 == 0 else {
            throw ClusterCertificateLifecycleError.tampered
        }
        self.rootURL = standardized
        self.rootDevice = metadata.st_dev
        self.rootInode = metadata.st_ino
    }

    func withLock<T>(createIfMissing: Bool = true, _ body: () throws -> T) throws -> T {
        let root = try openRoot()
        defer { close(root) }
        let lock = openat(
            root,
            Self.lockName,
            O_RDWR | (createIfMissing ? O_CREAT : 0) | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard lock >= 0 else {
            throw Self.persistence("lifecycle lock could not be opened")
        }
        defer { close(lock) }
        try validate(descriptor: lock, expectedMode: 0o600)
        guard flock(lock, LOCK_EX) == 0 else {
            throw Self.persistence("lifecycle lock could not be acquired")
        }
        defer { _ = flock(lock, LOCK_UN) }
        var lockedMetadata = stat()
        var namedMetadata = stat()
        guard fstat(lock, &lockedMetadata) == 0,
              fstatat(root, Self.lockName, &namedMetadata, AT_SYMLINK_NOFOLLOW) == 0,
              lockedMetadata.st_dev == namedMetadata.st_dev,
              lockedMetadata.st_ino == namedMetadata.st_ino else {
            throw ClusterCertificateLifecycleError.tampered
        }
        return try body()
    }

    func loadMetadata() throws -> ClusterCertificateLifecycleMetadata? {
        try read(
            name: Self.metadataName,
            format: "hostwright-cluster-certificate-metadata-v1",
            as: ClusterCertificateLifecycleMetadata.self
        )
    }

    func loadJournal() throws -> ClusterCertificateLifecycleJournal? {
        try read(
            name: Self.journalName,
            format: "hostwright-cluster-certificate-journal-v1",
            as: ClusterCertificateLifecycleJournal.self
        )
    }

    func saveMetadata(_ metadata: ClusterCertificateLifecycleMetadata) throws {
        try write(
            metadata,
            name: Self.metadataName,
            format: "hostwright-cluster-certificate-metadata-v1"
        )
    }

    func saveJournal(_ journal: ClusterCertificateLifecycleJournal) throws {
        try write(
            journal,
            name: Self.journalName,
            format: "hostwright-cluster-certificate-journal-v1"
        )
    }

    func removeJournal() throws {
        try remove(name: Self.journalName)
    }

    private func read<Value: Codable>(
        name: String,
        format: String,
        as _: Value.Type
    ) throws -> Value? {
        let root = try openRoot()
        defer { close(root) }
        let descriptor = openat(root, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT {
            return nil
        }
        guard descriptor >= 0 else {
            throw Self.persistence("\(name) could not be opened")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try validate(descriptor: descriptor, expectedMode: 0o600)
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_size > 0,
              metadata.st_size <= ClusterCertificateLifecycleContract.maximumStateBytes else {
            throw ClusterCertificateLifecycleError.tampered
        }
        let data: Data
        do {
            data = try handle.readToEnd() ?? Data()
        } catch {
            throw Self.persistence("\(name) could not be read")
        }
        let decoder = JSONDecoder()
        let encoder = Self.encoder()
        let envelope: Envelope
        do {
            envelope = try decoder.decode(Envelope.self, from: data)
            guard envelope.format == format,
                  envelope.payloadSHA256 == Self.sha256(envelope.payload),
                  try encoder.encode(envelope) == data else {
                throw ClusterCertificateLifecycleError.tampered
            }
            let value = try decoder.decode(Value.self, from: envelope.payload)
            guard try encoder.encode(value) == envelope.payload else {
                throw ClusterCertificateLifecycleError.tampered
            }
            return value
        } catch let error as ClusterCertificateLifecycleError {
            throw error
        } catch {
            throw ClusterCertificateLifecycleError.tampered
        }
    }

    private func write<Value: Codable>(
        _ value: Value,
        name: String,
        format: String
    ) throws {
        let encoder = Self.encoder()
        let payload: Data
        let data: Data
        do {
            payload = try encoder.encode(value)
            data = try encoder.encode(
                Envelope(
                    format: format,
                    payload: payload,
                    payloadSHA256: Self.sha256(payload)
                )
            )
        } catch {
            throw Self.persistence("\(name) could not be encoded")
        }
        guard data.count <= ClusterCertificateLifecycleContract.maximumStateBytes else {
            throw Self.persistence("\(name) exceeds the size limit")
        }
        let root = try openRoot()
        defer { close(root) }
        try validateExisting(root: root, name: name)
        let temporaryName = ".\(name).\(UUID().uuidString.lowercased()).tmp"
        let descriptor = openat(
            root,
            temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard descriptor >= 0 else {
            throw Self.persistence("\(name) staging file could not be created")
        }
        var published = false
        defer {
            close(descriptor)
            if !published {
                _ = unlinkat(root, temporaryName, 0)
            }
        }
        guard fchmod(descriptor, 0o600) == 0 else {
            throw Self.persistence("\(name) staging permissions could not be set")
        }
        try validate(descriptor: descriptor, expectedMode: 0o600)
        try data.withUnsafeBytes { rawBuffer in
            var offset = 0
            while offset < rawBuffer.count {
                guard let baseAddress = rawBuffer.baseAddress else {
                    throw Self.persistence("\(name) staging bytes are unavailable")
                }
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
                guard count > 0 else {
                    throw Self.persistence("\(name) staging write failed")
                }
                offset += count
            }
        }
        guard fsync(descriptor) == 0,
              renameat(root, temporaryName, root, name) == 0,
              fsync(root) == 0 else {
            throw Self.persistence("\(name) could not be atomically published")
        }
        published = true
    }

    private func remove(name: String) throws {
        let root = try openRoot()
        defer { close(root) }
        var metadata = stat()
        if fstatat(root, name, &metadata, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else {
                throw Self.persistence("\(name) could not be inspected")
            }
            return
        }
        guard metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == getuid(),
              metadata.st_nlink == 1,
              metadata.st_mode & 0o077 == 0 else {
            throw ClusterCertificateLifecycleError.tampered
        }
        guard unlinkat(root, name, 0) == 0, fsync(root) == 0 else {
            throw Self.persistence("\(name) could not be removed")
        }
    }

    private func openRoot() throws -> Int32 {
        let descriptor = open(
            rootURL.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard descriptor >= 0 else {
            throw Self.persistence("metadata root could not be opened")
        }
        do {
            try validate(descriptor: descriptor, expectedMode: 0o700, kind: S_IFDIR)
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0,
                  metadata.st_dev == rootDevice,
                  metadata.st_ino == rootInode else {
                throw ClusterCertificateLifecycleError.tampered
            }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    private func validateExisting(root: Int32, name: String) throws {
        var metadata = stat()
        if fstatat(root, name, &metadata, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else {
                throw Self.persistence("\(name) could not be inspected")
            }
            return
        }
        guard metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == getuid(),
              metadata.st_nlink == 1,
              metadata.st_mode & 0o077 == 0 else {
            throw ClusterCertificateLifecycleError.tampered
        }
    }

    private func validate(
        descriptor: Int32,
        expectedMode: mode_t,
        kind: mode_t = S_IFREG
    ) throws {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == kind,
              metadata.st_uid == getuid(),
              (kind != S_IFREG || metadata.st_nlink == 1),
              metadata.st_mode & 0o777 == expectedMode else {
            throw ClusterCertificateLifecycleError.tampered
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func persistence(
        _ reason: String
    ) -> ClusterCertificateLifecycleError {
        .persistenceFailure(reason)
    }
}
