import Darwin
import Foundation
import HostwrightNetworking

struct NetworkHelperIngressHandoff: Sendable {
  typealias Sender = @Sendable (NetworkHelperSocketHandoffTarget, Int32, URL, Int64) throws -> Void

  let directory: URL
  let send: Sender
}

enum NetworkHelperIngressUpstream {
  case local(ProjectIngressBackend)
  case remote(ProjectClusterServiceTarget, UUID)

  static func candidates(for route: ProjectIngressRouteBinding) -> [Self] {
    let local = route.backends.map(Self.local)
    guard let cluster = route.clusterTarget else { return local }
    return local + cluster.nodeUUIDs.map { .remote(cluster, $0) }
  }

  var serviceUUID: String? {
    if case .local(let backend) = self { return backend.serviceUUID }
    return nil
  }
}

extension NetworkHelperIngressListener {
  func connectUpstream(
    _ backend: NetworkHelperIngressUpstream, client: Int32, snapshot: NetworkHelperIngressConfiguration.Snapshot,
    route: ProjectIngressRouteBinding, method: String, timeoutMilliseconds: Int64
  ) throws -> Int32 {
    switch backend {
    case .local(let endpoint):
      return try connectLocal(endpoint, client: client, timeoutMilliseconds: timeoutMilliseconds)
    case .remote(let cluster, let node):
      let identity = snapshot.identity
      guard let handoff = snapshot.handoff, cluster.projectUUID.uuidString.lowercased() == identity.projectUUID,
            cluster.serviceName == route.targetServiceName, let port = UInt16(exactly: route.targetPort),
            let dns = UUID(uuidString: identity.dnsUUID), let fence = UUID(uuidString: identity.fencingToken) else {
        throw NetworkHelperError.bindingUnavailable
      }
      let deadline = NetworkHelperConnectionHandler.monotonicMilliseconds() + timeoutMilliseconds
      let target = try NetworkHelperSocketHandoffTarget(
        projectUUID: cluster.projectUUID, assignmentUUID: cluster.assignmentUUID, nodeUUID: node,
        serviceName: cluster.serviceName, port: port, socketKind: .ingressUpstream,
        ingress: .init(dnsUUID: dns, generation: identity.generation, fencingToken: fence, listenerName: snapshot.binding.name,
                       hostname: route.hostname, pathPrefix: route.pathPrefix, protocolName: route.protocolName, method: method,
                       waitsForConnection: true, connectionDeadlineMilliseconds: deadline)
      )
      return try connectRemote(target, client: client, handoff: handoff, deadline: deadline)
    }
  }

  private func connectRemote(
    _ target: NetworkHelperSocketHandoffTarget, client: Int32, handoff: NetworkHelperIngressHandoff, deadline: Int64
  ) throws -> Int32 {
    var pair: [Int32] = [-1, -1]
    guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw NetworkHelperError.bindingUnavailable }
    let local = pair[0], receiver = pair[1]
    guard Self.configure(local), Self.configure(receiver), trackUpstream(local, client: client) else {
      Darwin.close(local)
      Darwin.close(receiver)
      throw NetworkHelperError.bindingUnavailable
    }
    do {
      do {
        defer { Darwin.close(receiver) }
        let remaining = deadline - NetworkHelperConnectionHandler.monotonicMilliseconds()
        guard remaining > 0 else { throw NetworkHelperSocketHandoffError.timedOut }
        try handoff.send(target, receiver, handoff.directory, remaining)
      }
      try NetworkHelperSocketHandoff.waitForIngressConnection(on: local, by: deadline)
      return local
    } catch {
      closeTrackedDescriptor(local, client: client)
      throw error
    }
  }

  private func connectLocal(
    _ backend: ProjectIngressBackend,
    client: Int32,
    timeoutMilliseconds: Int64
  ) throws -> Int32 {
    let family =
      backend.address.contains(":")
      ? AF_INET6
      : AF_INET
    let descriptor = Darwin.socket(family, SOCK_STREAM, 0)
    guard descriptor >= 0 else {
      throw NetworkHelperError.bindingUnavailable
    }
    guard
      trackUpstream(
        descriptor,
        client: client
      )
    else {
      Darwin.close(descriptor)
      throw NetworkHelperError.bindingUnavailable
    }
    var succeeded = false
    defer {
      if !succeeded {
        closeTrackedDescriptor(
          descriptor,
          client: client
        )
      }
    }
    guard Self.configure(descriptor) else {
      throw NetworkHelperError.bindingUnavailable
    }
    let flags = fcntl(descriptor, F_GETFL)
    guard flags >= 0,
      fcntl(
        descriptor,
        F_SETFL,
        flags | O_NONBLOCK
      ) == 0
    else {
      throw NetworkHelperError.bindingUnavailable
    }
    let result = Self.withSocketAddress(
      backend.address,
      port: backend.port
    ) {
      Darwin.connect(descriptor, $0.address, $0.length)
    }
    if result != 0, errno != EINPROGRESS {
      throw NetworkHelperError.bindingUnavailable
    }
    var pollDescriptor = pollfd(
      fd: descriptor,
      events: Int16(POLLOUT),
      revents: 0
    )
    guard
      Darwin.poll(
        &pollDescriptor,
        1,
        Int32(
          min(
            timeoutMilliseconds,
            Int64(Int32.max)
          )
        )
      ) > 0
    else {
      throw NetworkHelperError.bindingUnavailable
    }
    var socketError: Int32 = 0
    var length = socklen_t(MemoryLayout<Int32>.size)
    guard
      getsockopt(
        descriptor,
        SOL_SOCKET,
        SO_ERROR,
        &socketError,
        &length
      ) == 0,
      socketError == 0
    else {
      throw NetworkHelperError.bindingUnavailable
    }
    succeeded = true
    return descriptor
  }
}
