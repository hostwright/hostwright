import Darwin
import Foundation

public struct ControlSocketIdentity: Equatable, Sendable {
  public let device: UInt64
  public let inode: UInt64

  public init(device: UInt64, inode: UInt64) {
    self.device = device
    self.inode = inode
  }
}

public final class ControlUnixSocketListener: @unchecked Sendable {
  public let path: String
  public let identity: ControlSocketIdentity
  public let rootIdentity: ControlSocketIdentity

  private let descriptor: Int32
  private let lock = NSLock()
  private var closed = false

  public init(path: String, recoverStaleSocket: Bool = false) throws {
    let url = URL(fileURLWithPath: path)
    let parent = url.deletingLastPathComponent().path
    let reconstructed = URL(fileURLWithPath: parent, isDirectory: true)
      .appendingPathComponent(url.lastPathComponent).path
    guard path.hasPrefix("/"), path == reconstructed,
      !url.lastPathComponent.isEmpty,
      url.lastPathComponent != ".",
      url.lastPathComponent != "..",
      try Self.canonicalExistingPath(parent) == parent
    else {
      throw PersistentControlServerError.unsafeSocketPath
    }
    var root = stat()
    guard lstat(parent, &root) == 0,
      (root.st_mode & S_IFMT) == S_IFDIR,
      (root.st_mode & 0o7777) == 0o700,
      root.st_uid == geteuid()
    else {
      throw PersistentControlServerError.unsafeSocketPath
    }
    var existing = stat()
    if lstat(path, &existing) == 0 {
      guard recoverStaleSocket else {
        throw PersistentControlServerError.socketAlreadyExists
      }
      try Self.removeVerifiedStaleSocket(path: path, status: existing)
    } else if errno != ENOENT {
      throw PersistentControlServerError.unsafeSocketPath
    }
    let rootIdentity = ControlSocketIdentity(
      device: UInt64(root.st_dev), inode: UInt64(root.st_ino))
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else {
      throw PersistentControlServerError.socketCreationFailed
    }
    var createdIdentity: ControlSocketIdentity?
    do {
      try ControlFrameCodec.configureNoSigPipe(descriptor: descriptor)
      var address = try Self.address(path)
      let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(descriptor, $0, Self.addressLength(path))
        }
      }
      guard bound == 0, chmod(path, 0o600) == 0 else {
        throw PersistentControlServerError.socketBindFailed
      }
      var socket = stat()
      var currentRoot = stat()
      guard lstat(path, &socket) == 0,
        (socket.st_mode & S_IFMT) == S_IFSOCK,
        (socket.st_mode & 0o7777) == 0o600,
        socket.st_uid == geteuid(),
        lstat(parent, &currentRoot) == 0,
        ControlSocketIdentity(
          device: UInt64(currentRoot.st_dev), inode: UInt64(currentRoot.st_ino)
        ) == rootIdentity
      else {
        throw PersistentControlServerError.socketIdentityChanged
      }
      let identity = ControlSocketIdentity(
        device: UInt64(socket.st_dev), inode: UInt64(socket.st_ino))
      createdIdentity = identity
      guard Darwin.listen(descriptor, 128) == 0 else {
        throw PersistentControlServerError.socketListenFailed
      }
      self.path = path
      self.descriptor = descriptor
      self.identity = identity
      self.rootIdentity = rootIdentity
    } catch {
      _ = Darwin.close(descriptor)
      if let createdIdentity {
        Self.removeOwnedSocket(path: path, identity: createdIdentity)
      }
      throw error
    }
  }

  deinit {
    closeAndRemoveOwnedSocket()
  }

  public func accept(timeoutMilliseconds: Int) throws -> Int32 {
    guard timeoutMilliseconds > 0 else {
      throw PersistentControlServerError.acceptFailed
    }
    var pollEntry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    let result = Darwin.poll(&pollEntry, 1, Int32(min(timeoutMilliseconds, Int(Int32.max))))
    guard result > 0, pollEntry.revents & Int16(POLLIN) != 0 else {
      throw PersistentControlServerError.acceptFailed
    }
    let accepted = Darwin.accept(descriptor, nil, nil)
    guard accepted >= 0 else {
      throw PersistentControlServerError.acceptFailed
    }
    do {
      try ControlFrameCodec.configureConnectedSocket(descriptor: accepted)
      return accepted
    } catch {
      _ = Darwin.close(accepted)
      throw error
    }
  }

  public func closeAndRemoveOwnedSocket() {
    lock.lock()
    defer { lock.unlock() }
    guard !closed else { return }
    closed = true
    _ = Darwin.close(descriptor)
    Self.removeOwnedSocket(path: path, identity: identity)
  }

  private static func removeOwnedSocket(path: String, identity: ControlSocketIdentity) {
    var status = stat()
    guard lstat(path, &status) == 0,
      (status.st_mode & S_IFMT) == S_IFSOCK,
      ControlSocketIdentity(device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
        == identity
    else { return }
    _ = unlink(path)
  }

  private static func removeVerifiedStaleSocket(path: String, status: stat) throws {
    guard (status.st_mode & S_IFMT) == S_IFSOCK,
      (status.st_mode & 0o7777) == 0o600,
      status.st_uid == geteuid()
    else {
      throw PersistentControlServerError.unsafeSocketPath
    }
    let pinned = ControlSocketIdentity(
      device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
    let probe = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard probe >= 0 else {
      throw PersistentControlServerError.socketCreationFailed
    }
    defer { _ = Darwin.close(probe) }
    var address = try Self.address(path)
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(probe, $0, Self.addressLength(path))
      }
    }
    if result == 0 {
      throw PersistentControlServerError.socketAlreadyExists
    }
    guard errno == ECONNREFUSED || errno == ENOENT else {
      throw PersistentControlServerError.socketAlreadyExists
    }
    if errno == ENOENT { return }
    var current = stat()
    guard lstat(path, &current) == 0,
      (current.st_mode & S_IFMT) == S_IFSOCK,
      (current.st_mode & 0o7777) == 0o600,
      current.st_uid == geteuid(),
      ControlSocketIdentity(
        device: UInt64(current.st_dev), inode: UInt64(current.st_ino)) == pinned
    else {
      throw PersistentControlServerError.socketIdentityChanged
    }
    guard unlink(path) == 0 else {
      throw PersistentControlServerError.socketIdentityChanged
    }
  }

  private static func canonicalExistingPath(_ path: String) throws -> String {
    guard let resolved = path.withCString({ realpath($0, nil) }) else {
      throw PersistentControlServerError.unsafeSocketPath
    }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  private static func address(_ path: String) throws -> sockaddr_un {
    let bytes = Array(path.utf8)
    guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path)
    else { throw PersistentControlServerError.unsafeSocketPath }
    var address = sockaddr_un()
    address.sun_len = UInt8(MemoryLayout<sa_family_t>.size + bytes.count + 1)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
      destination.initializeMemory(as: UInt8.self, repeating: 0)
      destination.copyBytes(from: bytes)
    }
    return address
  }

  private static func addressLength(_ path: String) -> socklen_t {
    socklen_t(MemoryLayout<sa_family_t>.size + path.utf8.count + 1)
  }
}
