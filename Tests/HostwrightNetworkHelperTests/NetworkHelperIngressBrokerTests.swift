import Darwin
import Foundation
import HostwrightNetworking
import Synchronization
@preconcurrency import Network
@preconcurrency import Security
import XCTest

@testable import HostwrightNetworkHelperCore

final class NetworkHelperIngressBrokerTests: XCTestCase {
  private let projectUUID = "11111111-1111-4111-8111-111111111111"
  private let dnsUUID = "22222222-2222-4222-8222-222222222222"

  func testMixedIngressBalancesAuthorizedLocalAndScopedRemoteHTTP() async throws {
    let directory = try RuntimeSocketFixture()
    defer { directory.remove() }
    let runtime = directory.directory
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let finished = DispatchSemaphore(value: 0)
    serveOnce(backend.descriptor, response: scopedIngressResponse("local"), finished: finished)
    let port = try availablePort()
    let identity = identity()
    let project = try XCTUnwrap(UUID(uuidString: identity.projectUUID))
    let node = UUID(), assignment = UUID()
    let cluster = ProjectClusterServiceTarget(projectUUID: project, assignmentUUID: assignment, serviceName: "api", nodeUUIDs: [node])
    let mixed = binding(port: port, backendPort: backend.port, clusterTarget: cluster)
    let health = ProjectIngressRouteBinding(
      hostname: "api.internal", pathPrefix: "/health", methods: ["GET"], protocolName: .http,
      targetServiceName: "api", targetServiceUUIDs: [projectUUID], targetPort: backend.port,
      backends: try XCTUnwrap(mixed.routes.first).backends
    )
    let route = ProjectIngressListenerBinding(
      name: mixed.name, bindAddress: mixed.bindAddress, port: port, exposure: .localhost,
      certificate: nil, routes: mixed.routes + [health]
    )
    let allowed = Mutex(false)
    let broker = NetworkHelperIngressBroker(runtimeDirectoryURL: runtime.directoryURL) { target, descriptor, _, timeout in
      try runtime.withConnectedSocket(timeoutMilliseconds: Int32(timeout)) { channel in
        try sendLocal(target, dataDescriptor: descriptor, to: channel)
      }
    }
    _ = try broker.apply(identity: identity, bindings: [route], policySHA256: String(repeating: "a", count: 64),
                         policyAuthorizer: { _ in allowed.withLock { $0 } })
    defer { broker.remove(identity: identity) }
    let wire = "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"
    let listener = directory.listener.descriptor
    XCTAssertTrue(try request(port: port, request: wire).hasPrefix("HTTP/1.1 403"))
    XCTAssertFalse(waitForReadable(listener, milliseconds: 0))
    XCTAssertEqual(finished.wait(timeout: .now()), .timedOut)
    allowed.withLock { $0 = true }
    XCTAssertTrue(try request(port: port, request: wire).hasSuffix("\r\n\r\nlocal"))
    XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
    XCTAssertFalse(waitForReadable(listener, milliseconds: 0))

    // A single-backend request on the same listener must not reset the mixed route's next selection.
    serveOnce(backend.descriptor, response: scopedIngressResponse("healthy"), finished: finished)
    let probe = wire.replacingOccurrences(of: "/v1", with: "/health")
    XCTAssertTrue(try request(port: port, request: probe).hasSuffix("\r\n\r\nhealthy"))
    XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
    XCTAssertFalse(waitForReadable(listener, milliseconds: 0))

    let queue = NetworkHelperSocketHandoffQueue()
    let pid = getpid()
    let receiver = Task.detached {
      guard waitForReadable(listener, milliseconds: 2_000) else { throw NetworkHelperError.ioFailure }
      let channel = Darwin.accept(listener, nil, nil)
      guard channel >= 0 else { throw NetworkHelperError.ioFailure }
      defer { Darwin.close(channel) }
      try NetworkHelperSocketHandoff.receive(fromHelper: channel, helperPID: pid, into: queue, authenticator: localAuthenticator) { target in
        guard target.socketKind == .ingressUpstream,
              target.projectUUID == project, target.assignmentUUID == assignment, target.nodeUUID == node,
              target.serviceName == "api", target.port == UInt16(backend.port),
              let ingress = target.ingress, ingress.dnsUUID == UUID(uuidString: identity.dnsUUID),
              ingress.generation == identity.generation, ingress.fencingToken == UUID(uuidString: identity.fencingToken),
              ingress.listenerName == "api", ingress.hostname == "api.internal", ingress.pathPrefix == "/v1",
              ingress.protocolName == .http, ingress.method == "GET" else { throw NetworkHelperSocketHandoffError.invalidTarget }
      }
      let socket = try XCTUnwrap(queue.pop())
      try socket.confirmIngressConnection()
      try await socket.withDescriptor { descriptor in
        guard waitForReadable(descriptor, milliseconds: 2_000) else { throw NetworkHelperError.ioFailure }
        let request = String(decoding: receiveUntilHeaders(descriptor), as: UTF8.self)
        XCTAssertTrue(request.hasPrefix("GET /v1 HTTP/1.1\r\n"))
        let response = scopedIngressResponse("remote")
        guard response.withCString({ Darwin.send(descriptor, $0, response.utf8.count, 0) }) == response.utf8.count else {
          throw NetworkHelperError.ioFailure
        }
      }
    }
    let response = Result { try request(port: port, request: wire) }
    try await receiver.value
    XCTAssertTrue(try response.get().hasSuffix("\r\n\r\nremote"))
    XCTAssertEqual(broker.accessLog(identity: identity).map(\.outcome), [.rejected, .forwarded, .forwarded, .forwarded])
    XCTAssertEqual(broker.accessLog(identity: identity).compactMap(\.targetServiceUUID), [projectUUID, projectUUID])

    let pending = ProjectClusterServiceTarget(projectUUID: project, assignmentUUID: assignment, serviceName: "api", nodeUUIDs: [])
    _ = try broker.apply(identity: identity, bindings: [binding(port: port, backendPort: backend.port, backends: [], clusterTarget: pending)])
    XCTAssertTrue(try request(port: port, request: wire).hasPrefix("HTTP/1.1 503"))
    XCTAssertFalse(waitForReadable(listener, milliseconds: 0))
    let foreign = ProjectClusterServiceTarget(projectUUID: UUID(), assignmentUUID: assignment, serviceName: "api", nodeUUIDs: [node])
    XCTAssertThrowsError(try broker.apply(identity: identity, bindings: [binding(port: port, backendPort: backend.port, clusterTarget: foreign)]))
  }

  func testRemoteIngressCanTryAnotherNodeBeforeSendingAPost() async throws {
    let directory = try RuntimeSocketFixture()
    defer { directory.remove() }
    let runtime = directory.directory
    let identity = identity()
    let project = try XCTUnwrap(UUID(uuidString: identity.projectUUID))
    let nodes = [
      try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001")),
      try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000002")),
    ]
    let remote = ProjectClusterServiceTarget(projectUUID: project, assignmentUUID: UUID(), serviceName: "api", nodeUUIDs: Set(nodes))
    let broker = NetworkHelperIngressBroker(runtimeDirectoryURL: runtime.directoryURL) { target, descriptor, _, timeout in
      try runtime.withConnectedSocket(timeoutMilliseconds: Int32(timeout)) { channel in
        try sendLocal(target, dataDescriptor: descriptor, to: channel)
      }
    }
    let port = try availablePort()
    _ = try broker.apply(identity: identity, bindings: [
      binding(port: port, backendPort: 8080, backends: [], clusterTarget: remote, methods: ["POST"]),
    ])
    defer { broker.remove(identity: identity) }

    let listener = directory.listener.descriptor
    let queue = NetworkHelperSocketHandoffQueue()
    let receiver = Task.detached {
      for (index, node) in nodes.enumerated() {
        guard waitForReadable(listener, milliseconds: 2_000) else { throw NetworkHelperError.ioFailure }
        let channel = Darwin.accept(listener, nil, nil)
        guard channel >= 0 else { throw NetworkHelperError.ioFailure }
        defer { Darwin.close(channel) }
        try NetworkHelperSocketHandoff.receive(fromHelper: channel, helperPID: getpid(), into: queue,
                                               authenticator: localAuthenticator) { target in
          guard target.nodeUUID == node, target.ingress?.method == "POST" else { throw NetworkHelperError.bindingUnavailable }
        }
        let upstream = try XCTUnwrap(queue.pop())
        try await upstream.withDescriptor { descriptor in
          if index == 0 {
            XCTAssertFalse(waitForReadable(descriptor, milliseconds: 100), "POST bytes reached an unconfirmed upstream.")
            return
          }
          try upstream.confirmIngressConnection()
          guard waitForReadable(descriptor, milliseconds: 2_000) else { throw NetworkHelperError.ioFailure }
          let header = String(decoding: receiveUntilHeaders(descriptor), as: UTF8.self)
          XCTAssertTrue(header.hasPrefix("POST /v1 HTTP/1.1\r\n"))
          let response = scopedIngressResponse("remote")
          guard response.withCString({ Darwin.send(descriptor, $0, response.utf8.count, 0) }) == response.utf8.count else {
            throw NetworkHelperError.ioFailure
          }
        }
      }
    }
    let wire = "POST /v1 HTTP/1.1\r\nHost: api.internal\r\nContent-Length: 0\r\n\r\n"
    let response = Result { try request(port: port, request: wire) }
    try await receiver.value
    XCTAssertTrue(try response.get().hasSuffix("\r\n\r\nremote"))
    XCTAssertEqual(broker.accessLog(identity: identity).map(\.outcome), [.forwarded])
  }

  func testRemoteIngressHandoffCarriesWebSocketUpgradeAndFrame() async throws {
    let directory = try RuntimeSocketFixture()
    defer { directory.remove() }
    let runtime = directory.directory
    let ingressPort = try availablePort()
    let identity = identity()
    let project = try XCTUnwrap(UUID(uuidString: identity.projectUUID))
    let node = UUID(), assignment = UUID()
    let remote = ProjectClusterServiceTarget(projectUUID: project, assignmentUUID: assignment, serviceName: "api", nodeUUIDs: [node])
    let broker = NetworkHelperIngressBroker(runtimeDirectoryURL: runtime.directoryURL) { target, descriptor, _, timeout in
      try runtime.withConnectedSocket(timeoutMilliseconds: Int32(timeout)) { channel in
        try sendLocal(target, dataDescriptor: descriptor, to: channel)
      }
    }
    _ = try broker.apply(identity: identity, bindings: [
      binding(port: ingressPort, backendPort: 8080, backends: [], protocolName: .websocket, clusterTarget: remote),
    ])
    defer { broker.remove(identity: identity) }

    let listener = directory.listener.descriptor
    let helperPID = getpid()
    let queue = NetworkHelperSocketHandoffQueue()
    let receiver = Task.detached {
      guard waitForReadable(listener, milliseconds: 2_000) else { throw NetworkHelperError.ioFailure }
      let channel = Darwin.accept(listener, nil, nil)
      guard channel >= 0 else { throw NetworkHelperError.ioFailure }
      defer { Darwin.close(channel) }
      try NetworkHelperSocketHandoff.receive(fromHelper: channel, helperPID: helperPID, into: queue, authenticator: localAuthenticator) { target in
        guard target.projectUUID == project, target.assignmentUUID == assignment, target.nodeUUID == node,
              target.port == 8080, target.ingress?.protocolName == .websocket, target.ingress?.method == "GET" else {
          throw NetworkHelperSocketHandoffError.invalidTarget
        }
      }
      let upstream = try XCTUnwrap(queue.pop())
      try upstream.confirmIngressConnection()
      try await upstream.withDescriptor { descriptor in
        guard waitForReadable(descriptor, milliseconds: 2_000) else { throw NetworkHelperError.ioFailure }
        let header = String(decoding: receiveUntilHeaders(descriptor), as: UTF8.self)
        XCTAssertTrue(header.lowercased().contains("upgrade: websocket"))
        var reply = Data(("HTTP/1.1 101 Switching Protocols\r\n"
          + "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: BACScCJPNqyz+UBoqMH89VmURoA=\r\n\r\n").utf8)
        reply.append(contentsOf: [0x81, 0x02, 0x6f, 0x6b])
        guard reply.withUnsafeBytes({ Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }) == reply.count else {
          throw NetworkHelperError.ioFailure
        }
      }
    }
    let upgrade = "GET /v1 HTTP/1.1\r\nHost: api.internal\r\nConnection: Upgrade\r\n"
      + "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: MDEyMzQ1Njc4OWFiY2RlZg==\r\n\r\n"
    let reply = Result { try requestBytes(port: ingressPort, request: upgrade) }
    try await receiver.value
    let received = try reply.get()
    XCTAssertTrue(received.starts(with: "HTTP/1.1 101 Switching Protocols".utf8))
    XCTAssertEqual(Data(received.suffix(4)), Data([0x81, 0x02, 0x6f, 0x6b]))
  }

  func testParserProducesCanonicalRouteFields() throws {
    let request = try NetworkHelperIngressHTTPParser.parse(
      headerData: Data(
        "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n".utf8
      ),
      body: Data()
    )

    XCTAssertEqual(request.method, "GET")
    XCTAssertEqual(request.path, "/v1")
    XCTAssertEqual(request.hostname, "api.internal")
    XCTAssertFalse(request.isWebSocket)
  }

  func testWebSocketHandshakeIsValidatedAndForwarded() throws {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let finished = DispatchSemaphore(value: 0)
    serveOnce(
      backend.descriptor,
      response:
        "HTTP/1.1 101 Switching Protocols\r\n"
        + "upgrade: websocket\r\nconnection: upgrade\r\n\r\n",
      finished: finished
    )

    let ingressPort = try availablePort()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: identity(),
      bindings: [
        binding(
          port: ingressPort,
          backendPort: backend.port,
          protocolName: .websocket
        )
      ]
    )
    defer { broker.remove(identity: identity()) }

    let response = try request(
      port: ingressPort,
      request:
        "GET /v1 HTTP/1.1\r\n" + "Host: api.internal\r\n" + "Connection: Upgrade\r\n"
        + "Upgrade: websocket\r\n" + "Sec-WebSocket-Version: 13\r\n"
        + "Sec-WebSocket-Key: MDEyMzQ1Njc4OWFiY2RlZg==\r\n\r\n"
    )
    XCTAssertTrue(
      response.hasPrefix("HTTP/1.1 101 Switching Protocols"),
      response
    )
    XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)

    let incomplete = Data(
      ("GET /v1 HTTP/1.1\r\n" + "Host: api.internal\r\n" + "Connection: Upgrade\r\n"
        + "Upgrade: websocket\r\n\r\n").utf8
    )
    XCTAssertThrowsError(
      try NetworkHelperIngressHTTPParser.parse(
        headerData: incomplete,
        body: Data()
      )
    )
  }

  func testForwardsMatchingHTTPRouteToReadyBackend() throws {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let finished = DispatchSemaphore(value: 0)
    serveOnce(
      backend.descriptor,
      response: "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok",
      finished: finished)

    let ingressPort = try availablePort()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: identity(),
      bindings: [binding(port: ingressPort, backendPort: backend.port)]
    )
    defer { broker.remove(identity: identity()) }

    let wireRequest = "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"
    let parsed = try NetworkHelperIngressHTTPParser.parse(
      headerData: Data(wireRequest.utf8),
      body: Data()
    )
    XCTAssertEqual(parsed.hostname, "api.internal")
    XCTAssertEqual(parsed.path, "/v1")
    XCTAssertEqual(parsed.method, "GET")

    let response = try request(
      port: ingressPort,
      request: wireRequest
    )
    XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK"), response)
    XCTAssertTrue(response.hasSuffix("\r\n\r\nok"), response)
    XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
  }

  func testHTTPConnectionDoesNotForwardASecondUnauthorizedRequest()
    throws
  {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let firstReceived = DispatchSemaphore(value: 0)
    let inspectSecond = DispatchSemaphore(value: 0)
    let secondReceived = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    serveOneRequestAndDetectSecond(
      backend.descriptor,
      firstReceived: firstReceived,
      inspectSecond: inspectSecond,
      secondReceived: secondReceived,
      finished: finished
    )

    let ingressPort = try availablePort()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: identity(),
      bindings: [
        binding(
          port: ingressPort,
          backendPort: backend.port
        )
      ]
    )
    defer { broker.remove(identity: identity()) }

    let client = try connect(port: ingressPort)
    defer { Darwin.close(client) }
    let allowed =
      "GET /v1 HTTP/1.1\r\n"
      + "Host: api.internal\r\n"
      + "Connection: keep-alive\r\n\r\n"
    XCTAssertEqual(
      allowed.withCString {
        Darwin.send(client, $0, strlen($0), 0)
      },
      allowed.utf8.count
    )
    XCTAssertEqual(
      firstReceived.wait(timeout: .now() + 2),
      .success
    )
    XCTAssertTrue(
      waitForReadable(client, milliseconds: 2_000)
    )
    let response = String(
      data: receiveUntilHeaders(client),
      encoding: .utf8
    )
    XCTAssertTrue(
      response?.hasPrefix("HTTP/1.1 200 OK") == true,
      response ?? ""
    )

    let unauthorized =
      "POST /admin HTTP/1.1\r\n"
      + "Host: forbidden.internal\r\n"
      + "Connection: close\r\n"
      + "Content-Length: 0\r\n\r\n"
    XCTAssertEqual(
      unauthorized.withCString {
        Darwin.send(client, $0, strlen($0), 0)
      },
      unauthorized.utf8.count
    )
    inspectSecond.signal()

    XCTAssertEqual(
      finished.wait(timeout: .now() + 2),
      .success
    )
    XCTAssertEqual(
      secondReceived.wait(timeout: .now()),
      .timedOut
    )
  }

  func testIngressPolicyReplacementRollbackAndRuleLossFailClosed()
    throws
  {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let finished = DispatchSemaphore(value: 0)
    serveMany(
      backend.descriptor,
      count: 2,
      response: response(body: "allowed"),
      finished: finished
    )

    let activeIdentity = identity()
    let allowPlan = try NetworkPolicyCompiler.compile(
      projectName: "demo",
      projectUUID: projectUUID,
      generation: activeIdentity.generation,
      services: [(
        name: "api",
        resourceUUID: dnsUUID,
        policy: HostwrightServiceNetworkPolicy(ingress: [
          HostwrightNetworkPolicyRule(
            protocolName: .tcp,
            address: "127.0.0.1/32",
            port: backend.port,
            dns: "api.internal"
          )
        ])
      )]
    )
    let denyPlan = try NetworkPolicyCompiler.compile(
      projectName: "demo",
      projectUUID: projectUUID,
      generation: activeIdentity.generation,
      services: [(
        name: "api",
        resourceUUID: dnsUUID,
        policy: HostwrightServiceNetworkPolicy()
      )]
    )
    let policyBroker = NetworkHelperPolicyBroker()
    _ = try policyBroker.apply(
      identity: activeIdentity,
      plan: allowPlan
    )
    let ingressPort = try availablePort()
    let ingressBinding = binding(
      port: ingressPort,
      backendPort: backend.port
    )
    let broker = NetworkHelperIngressBroker()
    let allowAuthorizer: @Sendable (NetworkPolicyFlow) -> Bool = {
      policyBroker.allows(
        identity: activeIdentity,
        expectedSHA256: allowPlan.sha256,
        flow: $0
      )
    }
    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [ingressBinding],
      policySHA256: allowPlan.sha256,
      policyAuthorizer: allowAuthorizer
    )
    defer { broker.remove(identity: activeIdentity) }

    let wireRequest =
      "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"
    XCTAssertTrue(
      try request(port: ingressPort, request: wireRequest)
        .hasPrefix("HTTP/1.1 200 OK")
    )

    XCTAssertThrowsError(
      try broker.apply(
        identity: activeIdentity,
        bindings: [ingressBinding],
        policySHA256: denyPlan.sha256
      )
    ) {
      XCTAssertEqual(
        $0 as? NetworkHelperError,
        .invalidRequest
      )
    }
    XCTAssertTrue(
      try request(port: ingressPort, request: wireRequest)
        .hasPrefix("HTTP/1.1 200 OK")
    )

    _ = try policyBroker.apply(
      identity: activeIdentity,
      plan: denyPlan
    )
    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [ingressBinding],
      policySHA256: denyPlan.sha256,
      policyAuthorizer: {
        policyBroker.allows(
          identity: activeIdentity,
          expectedSHA256: denyPlan.sha256,
          flow: $0
        )
      }
    )
    XCTAssertTrue(
      try request(port: ingressPort, request: wireRequest)
        .hasPrefix("HTTP/1.1 403 Forbidden")
    )

    _ = try policyBroker.apply(
      identity: activeIdentity,
      plan: allowPlan
    )
    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [ingressBinding],
      policySHA256: allowPlan.sha256,
      policyAuthorizer: allowAuthorizer
    )
    policyBroker.remove(identity: activeIdentity)
    XCTAssertTrue(
      try request(port: ingressPort, request: wireRequest)
        .hasPrefix("HTTP/1.1 403 Forbidden")
    )
    XCTAssertEqual(
      finished.wait(timeout: .now() + 2),
      .success
    )
  }

  func testIngressPolicyRejectsPlaintextRequestBeforeBackendConnection()
    throws
  {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let finished = DispatchSemaphore(value: 0)
    serveOnce(
      backend.descriptor,
      response: "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok",
      finished: finished
    )

    let ingressPort = try availablePort()
    let plan = try NetworkPolicyCompiler.compile(
      projectName: "demo",
      projectUUID: projectUUID,
      generation: 1,
      services: [(
        name: "api",
        resourceUUID: projectUUID,
        policy: HostwrightServiceNetworkPolicy(
          ingress: [
            HostwrightNetworkPolicyRule(
              protocolName: .tcp,
              port: backend.port,
              dns: "allowed.internal"
            )
          ]
        )
      )]
    )
    let activeIdentity = identity()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [binding(port: ingressPort, backendPort: backend.port)],
      policySHA256: plan.sha256,
      policyAuthorizer: { plan.allows($0) }
    )
    defer { broker.remove(identity: activeIdentity) }

    let response = try request(
      port: ingressPort,
      request: "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"
    )
    XCTAssertTrue(response.hasPrefix("HTTP/1.1 403 Forbidden"), response)
    XCTAssertEqual(finished.wait(timeout: .now() + 0.2), .timedOut)
    XCTAssertEqual(
      broker.accessLog(identity: activeIdentity).last?.outcome,
      .rejected
    )
  }

  func testIngressPolicyAllowsTLSRouteWhenExactRuleMatches() throws {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let finished = DispatchSemaphore(value: 0)
    serveOnce(
      backend.descriptor,
      response: response(body: "secure-policy"),
      finished: finished
    )

    let store = CertificateIdentityStore()
    let certificateUUID = UUID().uuidString.lowercased()
    let scope = try CertificateIdentityScope(
      projectUUID: projectUUID,
      certificateUUID: certificateUUID,
      generation: 1
    )
    let server = try store.generateLocalIdentity(
      scope: scope,
      dnsNames: ["api.internal"]
    )
    defer {
      cleanup(
        store: store,
        scope: scope,
        handle: server
      )
    }

    let ingressPort = try availablePort()
    let plan = try NetworkPolicyCompiler.compile(
      projectName: "demo",
      projectUUID: projectUUID,
      generation: 1,
      services: [(
        name: "api",
        resourceUUID: projectUUID,
        policy: HostwrightServiceNetworkPolicy(
          ingress: [
            HostwrightNetworkPolicyRule(
              protocolName: .tcp,
              port: backend.port,
              dns: "api.internal"
            )
          ]
        )
      )]
    )
    let activeIdentity = identity()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [
        binding(
          port: ingressPort,
          backendPort: backend.port,
          certificate: "local"
        )
      ],
      certificateIdentities: ["local": server],
      policySHA256: plan.sha256,
      policyAuthorizer: { plan.allows($0) }
    )
    defer { broker.remove(identity: activeIdentity) }

    let response = try tlsRequest(
      port: ingressPort,
      serverName: "api.internal",
      trustAnchor: try XCTUnwrap(server.certificateChain.last),
      request: "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"
    )
    XCTAssertTrue(response.hasSuffix("\r\n\r\nsecure-policy"), response)
    XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
    XCTAssertEqual(
      broker.accessLog(identity: activeIdentity).last?.outcome,
      .forwarded
    )
  }

  func testCertificateBoundIngressRequiresExactIdentityBeforeListening()
    throws
  {
    let ingressPort = try availablePort()
    let broker = NetworkHelperIngressBroker()

    XCTAssertThrowsError(
      try broker.apply(
        identity: identity(),
        bindings: [
          binding(
            port: ingressPort,
            backendPort: 8_080,
            certificate: "local"
          )
        ]
      )
    ) {
      XCTAssertEqual(
        $0 as? NetworkHelperError,
        .certificateUnavailable
      )
    }
    XCTAssertThrowsError(try connect(port: ingressPort))
    XCTAssertFalse(broker.hasActiveBindings)
  }

  func testTLS13ForwardingRotationAndFailedReplacementRecovery()
    throws
  {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let backendFinished = DispatchSemaphore(value: 0)
    serveMany(
      backend.descriptor,
      count: 4,
      response: response(body: "secure"),
      finished: backendFinished
    )

    let store = CertificateIdentityStore()
    let certificateUUID = UUID().uuidString.lowercased()
    let firstScope = try CertificateIdentityScope(
      projectUUID: projectUUID,
      certificateUUID: certificateUUID,
      generation: 1
    )
    let expiredScope = try CertificateIdentityScope(
      projectUUID: projectUUID,
      certificateUUID: certificateUUID,
      generation: 2
    )
    let rotatedScope = try CertificateIdentityScope(
      projectUUID: projectUUID,
      certificateUUID: certificateUUID,
      generation: 3
    )
    let first = try store.generateLocalIdentity(
      scope: firstScope,
      dnsNames: ["api.internal"]
    )
    let expired = try store.generateLocalIdentity(
      scope: expiredScope,
      dnsNames: ["api.internal"],
      validity: 1,
      now: Date().addingTimeInterval(-86_400)
    )
    let rotated = try store.generateLocalIdentity(
      scope: rotatedScope,
      dnsNames: ["api.internal"]
    )
    defer {
      cleanup(
        store: store,
        scope: firstScope,
        handle: first
      )
      cleanup(
        store: store,
        scope: expiredScope,
        handle: expired
      )
      cleanup(
        store: store,
        scope: rotatedScope,
        handle: rotated
      )
    }

    let ingressPort = try availablePort()
    let activeIdentity = identity()
    let binding = binding(
      port: ingressPort,
      backendPort: backend.port,
      certificate: "local"
    )
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [binding],
      certificateIdentities: ["local": first]
    )
    defer { broker.remove(identity: activeIdentity) }

    let wireRequest =
      "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"
    XCTAssertTrue(
      try tlsRequest(
        port: ingressPort,
        serverName: "api.internal",
        trustAnchor: try XCTUnwrap(
          first.certificateChain.last
        ),
        request: wireRequest
      ).hasSuffix("\r\n\r\nsecure")
    )

    XCTAssertThrowsError(
      try broker.apply(
        identity: activeIdentity,
        bindings: [binding],
        certificateIdentities: ["local": expired]
      )
    ) {
      XCTAssertEqual(
        $0 as? NetworkHelperError,
        .invalidCertificate
      )
    }
    XCTAssertTrue(
      try tlsRequest(
        port: ingressPort,
        serverName: "api.internal",
        trustAnchor: try XCTUnwrap(
          first.certificateChain.last
        ),
        request: wireRequest
      ).hasSuffix("\r\n\r\nsecure")
    )

    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [binding],
      certificateIdentities: ["local": rotated]
    )
    XCTAssertTrue(
      try tlsRequest(
        port: ingressPort,
        serverName: "api.internal",
        trustAnchor: try XCTUnwrap(
          rotated.certificateChain.last
        ),
        request: wireRequest
      ).hasSuffix("\r\n\r\nsecure")
    )
    XCTAssertThrowsError(
      try tlsRequest(
        port: ingressPort,
        serverName: "api.internal",
        trustAnchor: try XCTUnwrap(
          first.certificateChain.last
        ),
        request: wireRequest
      )
    )
    XCTAssertEqual(
      backendFinished.wait(timeout: .now() + 2),
      .success
    )
  }

  func testMutualTLSRequiresExactClientIdentity() throws {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let backendFinished = DispatchSemaphore(value: 0)
    serveOnce(
      backend.descriptor,
      response: response(body: "mutual"),
      finished: backendFinished
    )

    let store = CertificateIdentityStore()
    let issuerScope = try CertificateIdentityScope(
      projectUUID: projectUUID,
      certificateUUID: UUID().uuidString.lowercased(),
      generation: 1
    )
    let peerScope = try CertificateIdentityScope(
      projectUUID: projectUUID,
      certificateUUID: UUID().uuidString.lowercased(),
      generation: 1
    )
    let peerIdentity = try HostwrightMutualTLSIdentity(
      projectUUID: projectUUID,
      resourceUUID: peerScope.certificateUUID,
      role: .workload,
      generation: 1
    )
    let server = try store.generateLocalIdentity(
      scope: issuerScope,
      dnsNames: ["api.internal"]
    )
    let client = try store.issueManagedClientIdentity(
      issuerScope: issuerScope,
      peerScope: peerScope,
      role: .workload,
      uriSAN: peerIdentity.uriSAN
    )
    defer {
      try? store.cleanupManagedClientIdentity(
        peerScope: peerScope,
        expectedLeafSHA256:
          client.metadata.certificateSHA256
      )
      cleanup(
        store: store,
        scope: issuerScope,
        handle: server
      )
    }
    let trustAnchor = try XCTUnwrap(
      server.certificateChain.first
    )
    let policy = try NetworkHelperMutualTLSPolicy(
      trustAnchors: [trustAnchor],
      trustedPeers: [
        try NetworkHelperTrustedPeer(
          identityURI: peerIdentity.uriSAN,
          certificateSHA256:
            client.metadata.certificateSHA256
        )
      ]
    )
    let ingressPort = try availablePort()
    let activeIdentity = identity()
    let networkPolicy = try NetworkPolicyCompiler.compile(
      projectName: "demo",
      projectUUID: projectUUID,
      generation: activeIdentity.generation,
      services: [(
        name: "api",
        resourceUUID: dnsUUID,
        policy: HostwrightServiceNetworkPolicy(ingress: [
          HostwrightNetworkPolicyRule(
            identity: peerIdentity.uriSAN,
            protocolName: .tcp,
            port: backend.port,
            dns: "api.internal"
          )
        ])
      )]
    )
    let networkPolicyBroker = NetworkHelperPolicyBroker()
    _ = try networkPolicyBroker.apply(
      identity: activeIdentity,
      plan: networkPolicy
    )
    let binding = ProjectIngressListenerBinding(
      name: "api",
      bindAddress: "127.0.0.1",
      port: ingressPort,
      exposure: HostwrightPortExposurePolicy(
        scope: .localhost,
        authentication: .mutualTLS
      ),
      certificate: "local",
      peerIdentities: [peerIdentity],
      routes: [
        ProjectIngressRouteBinding(
          hostname: "api.internal",
          pathPrefix: "/v1",
          methods: ["GET"],
          protocolName: .http,
          targetServiceName: "api",
          targetServiceUUIDs: [projectUUID],
          targetPort: backend.port,
          backends: [
            ProjectIngressBackend(
              serviceUUID: projectUUID,
              address: "127.0.0.1",
              port: backend.port
            )
          ]
        )
      ]
    )
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [binding],
      certificateIdentities: ["local": server],
      policySHA256: networkPolicy.sha256,
      policyAuthorizer: {
        networkPolicyBroker.allows(
          identity: activeIdentity,
          expectedSHA256: networkPolicy.sha256,
          flow: $0
        )
      },
      mutualTLSPolicies: ["local": policy]
    )
    defer { broker.remove(identity: activeIdentity) }

    let wireRequest =
      "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"
    XCTAssertThrowsError(
      try tlsRequest(
        port: ingressPort,
        serverName: "api.internal",
        trustAnchor: trustAnchor,
        request: wireRequest
      )
    )
    XCTAssertTrue(
      try tlsRequest(
        port: ingressPort,
        serverName: "api.internal",
        trustAnchor: trustAnchor,
        clientIdentity: client,
        request: wireRequest
      ).hasSuffix("\r\n\r\nmutual")
    )
    XCTAssertEqual(
      backendFinished.wait(timeout: .now() + 2),
      .success
    )
    let audit = broker.mutualTLSAudit(
      identity: activeIdentity
    )
    XCTAssertTrue(
      audit.contains {
        $0.allowed && $0.reason == .allowed && $0.identityURI == peerIdentity.uriSAN
      })
    XCTAssertTrue(audit.contains { !$0.allowed })
  }

  func testListenerModeReplacementNeverRetainsWeakerAuthentication()
    throws
  {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let backendFinished = DispatchSemaphore(value: 0)

    let store = CertificateIdentityStore()
    let issuerScope = try CertificateIdentityScope(
      projectUUID: projectUUID,
      certificateUUID: UUID().uuidString.lowercased(),
      generation: 1
    )
    let peerScope = try CertificateIdentityScope(
      projectUUID: projectUUID,
      certificateUUID: UUID().uuidString.lowercased(),
      generation: 1
    )
    let peerIdentity = try HostwrightMutualTLSIdentity(
      projectUUID: projectUUID,
      resourceUUID: peerScope.certificateUUID,
      role: .workload,
      generation: 1
    )
    let server = try store.generateLocalIdentity(
      scope: issuerScope,
      dnsNames: ["api.internal"]
    )
    let client = try store.issueManagedClientIdentity(
      issuerScope: issuerScope,
      peerScope: peerScope,
      role: .workload,
      uriSAN: peerIdentity.uriSAN
    )
    defer {
      try? store.cleanupManagedClientIdentity(
        peerScope: peerScope,
        expectedLeafSHA256:
          client.metadata.certificateSHA256
      )
      cleanup(
        store: store,
        scope: issuerScope,
        handle: server
      )
    }

    let trustAnchor = try XCTUnwrap(
      server.certificateChain.first
    )
    let policy = try NetworkHelperMutualTLSPolicy(
      trustAnchors: [trustAnchor],
      trustedPeers: [
        try NetworkHelperTrustedPeer(
          identityURI: peerIdentity.uriSAN,
          certificateSHA256:
            client.metadata.certificateSHA256
        )
      ]
    )
    let ingressPort = try availablePort()
    let activeIdentity = identity()
    let tls = binding(
      port: ingressPort,
      backendPort: backend.port,
      certificate: "local"
    )
    let mutualTLS = ProjectIngressListenerBinding(
      name: tls.name,
      bindAddress: tls.bindAddress,
      port: tls.port,
      exposure: HostwrightPortExposurePolicy(
        scope: .localhost,
        authentication: .mutualTLS
      ),
      certificate: "local",
      peerIdentities: [peerIdentity],
      routes: tls.routes
    )
    let broker = NetworkHelperIngressBroker()
    defer { broker.remove(identity: activeIdentity) }
    let wireRequest =
      "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"

    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [tls],
      certificateIdentities: ["local": server]
    )
    serveOnce(
      backend.descriptor,
      response: response(body: "replaced"),
      finished: backendFinished
    )
    XCTAssertTrue(
      try tlsRequest(
        port: ingressPort,
        serverName: "api.internal",
        trustAnchor: trustAnchor,
        request: wireRequest
      ).hasSuffix("\r\n\r\nreplaced")
    )
    XCTAssertEqual(
      backendFinished.wait(timeout: .now() + 2),
      .success
    )

    do {
      _ = try broker.apply(
        identity: activeIdentity,
        bindings: [mutualTLS],
        certificateIdentities: ["local": server],
        mutualTLSPolicies: ["local": policy]
      )
      XCTAssertThrowsError(
        try tlsRequest(
          port: ingressPort,
          serverName: "api.internal",
          trustAnchor: trustAnchor,
          request: wireRequest
        )
      )
      XCTAssertFalse(
        waitForReadable(backend.descriptor, milliseconds: 0),
        "Unauthenticated request reached the backend"
      )
      serveOnce(
        backend.descriptor,
        response: response(body: "replaced"),
        finished: backendFinished
      )
      XCTAssertTrue(
        try tlsRequest(
          port: ingressPort,
          serverName: "api.internal",
          trustAnchor: trustAnchor,
          clientIdentity: client,
          request: wireRequest
        ).hasSuffix("\r\n\r\nreplaced")
      )
      XCTAssertEqual(
        backendFinished.wait(timeout: .now() + 2),
        .success
      )
    } catch {
      XCTAssertEqual(
        error as? NetworkHelperError,
        .bindingUnavailable
      )
      XCTAssertFalse(broker.hasActiveBindings)
      XCTAssertThrowsError(
        try tlsRequest(
          port: ingressPort,
          serverName: "api.internal",
          trustAnchor: trustAnchor,
          request: wireRequest
        )
      )
    }

    let transitionPort = try availablePort()
    let transitionIdentity = NetworkHelperDNSIdentity(
      projectUUID: projectUUID,
      dnsUUID: UUID().uuidString.lowercased(),
      generation: 1,
      fencingToken:
        "33333333-3333-4333-8333-333333333333"
    )
    let transitionPlaintext = binding(
      port: transitionPort,
      backendPort: backend.port
    )
    let transitionTLS = binding(
      port: transitionPort,
      backendPort: backend.port,
      certificate: "local"
    )
    let transitionBroker = NetworkHelperIngressBroker()
    defer {
      transitionBroker.remove(identity: transitionIdentity)
    }
    _ = try transitionBroker.apply(
      identity: transitionIdentity,
      bindings: [transitionPlaintext]
    )
    _ = try transitionBroker.apply(
      identity: transitionIdentity,
      bindings: [transitionTLS],
      certificateIdentities: ["local": server]
    )
    _ = try transitionBroker.apply(
      identity: transitionIdentity,
      bindings: [transitionPlaintext]
    )
    XCTAssertTrue(transitionBroker.hasActiveBindings)
  }

  func testMissingRouteReturnsNotFound() throws {
    let broker = NetworkHelperIngressBroker()
    let port = try availablePort()
    _ = try broker.apply(
      identity: identity(),
      bindings: [binding(port: port, backendPort: 8_080)]
    )
    defer { broker.remove(identity: identity()) }

    let response = try request(
      port: port,
      request: "GET /missing HTTP/1.1\r\nHost: api.internal\r\n\r\n"
    )
    XCTAssertTrue(response.hasPrefix("HTTP/1.1 404 Not Found"))
  }

  func testNoReadyBackendReturnsServiceUnavailable() throws {
    let broker = NetworkHelperIngressBroker()
    let port = try availablePort()
    _ = try broker.apply(
      identity: identity(),
      bindings: [binding(port: port, backendPort: 8_080, backends: [])]
    )
    defer { broker.remove(identity: identity()) }

    let response = try request(
      port: port,
      request: "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"
    )
    XCTAssertTrue(
      response.hasPrefix("HTTP/1.1 503 Service Unavailable"),
      response
    )
  }

  func testConflictingEndpointIsRejectedAcrossProjects() throws {
    let broker = NetworkHelperIngressBroker()
    let port = try availablePort()
    _ = try broker.apply(
      identity: identity(),
      bindings: [binding(port: port, backendPort: 8_080)]
    )
    defer { broker.remove(identity: identity()) }

    XCTAssertThrowsError(
      try broker.apply(
        identity: identity(project: "33333333-3333-4333-8333-333333333333"),
        bindings: [binding(port: port, backendPort: 8_081)]
      )
    ) { error in
      XCTAssertEqual(error as? NetworkHelperError, .bindingUnavailable)
    }
  }

  func testPartialListenerAcquisitionClosesEarlierDescriptors() throws {
    let first = try makeServer()
    let second = try makeServer()
    let freePort: Int
    let occupied: (descriptor: Int32, port: Int)
    if first.port < second.port {
      Darwin.close(first.descriptor)
      freePort = first.port
      occupied = second
    } else {
      Darwin.close(second.descriptor)
      freePort = second.port
      occupied = first
    }
    defer { Darwin.close(occupied.descriptor) }

    let broker = NetworkHelperIngressBroker()
    XCTAssertThrowsError(
      try broker.apply(
        identity: identity(),
        bindings: [
          binding(
            name: "first",
            port: freePort,
            backendPort: 8_080
          ),
          binding(
            name: "second",
            port: occupied.port,
            backendPort: 8_081
          ),
        ]
      )
    )
    XCTAssertThrowsError(try connect(port: freePort))
    XCTAssertFalse(broker.hasActiveBindings)
  }

  func testImmutableReloadUsesSameListenerWithNewRouteGeneration() throws {
    let first = try makeServer()
    let second = try makeServer()
    defer {
      Darwin.close(first.descriptor)
      Darwin.close(second.descriptor)
    }
    let firstFinished = DispatchSemaphore(value: 0)
    let secondFinished = DispatchSemaphore(value: 0)
    serveOnce(
      first.descriptor,
      response: "HTTP/1.1 200 OK\r\ncontent-length: 3\r\nconnection: close\r\n\r\none",
      finished: firstFinished)
    serveOnce(
      second.descriptor,
      response: "HTTP/1.1 200 OK\r\ncontent-length: 3\r\nconnection: close\r\n\r\ntwo",
      finished: secondFinished)

    let ingressPort = try availablePort()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: identity(),
      bindings: [binding(port: ingressPort, backendPort: first.port)]
    )
    defer { broker.remove(identity: identity()) }
    XCTAssertTrue(
      try request(
        port: ingressPort,
        request: "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"
      ).hasSuffix("\r\n\r\none")
    )
    XCTAssertEqual(firstFinished.wait(timeout: .now() + 2), .success)

    _ = try broker.apply(
      identity: identity(),
      bindings: [binding(port: ingressPort, backendPort: second.port)]
    )
    XCTAssertTrue(
      try request(
        port: ingressPort,
        request: "GET /v1 HTTP/1.1\r\nHost: api.internal\r\n\r\n"
      ).hasSuffix("\r\n\r\ntwo")
    )
    XCTAssertEqual(secondFinished.wait(timeout: .now() + 2), .success)
  }

  func testFailoverReachesThirdBackendWithinSharedConnectDeadline() throws {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let finished = DispatchSemaphore(value: 0)
    serveOnce(
      backend.descriptor,
      response: response(body: "third"),
      finished: finished
    )

    let ingressPort = try availablePort()
    let broker = NetworkHelperIngressBroker()
    let backends = [
      ProjectIngressBackend(
        serviceUUID:
          "00000000-0000-4000-8000-000000000001",
        address: "127.0.0.2",
        port: backend.port
      ),
      ProjectIngressBackend(
        serviceUUID:
          "00000000-0000-4000-8000-000000000002",
        address: "127.0.0.3",
        port: backend.port
      ),
      ProjectIngressBackend(
        serviceUUID: projectUUID,
        address: "127.0.0.1",
        port: backend.port
      ),
    ]
    _ = try broker.apply(
      identity: identity(),
      bindings: [
        ProjectIngressListenerBinding(
          name: "api",
          bindAddress: "127.0.0.1",
          port: ingressPort,
          exposure: .localhost,
          routes: [
            ProjectIngressRouteBinding(
              hostname: "api.internal",
              pathPrefix: "/v1",
              methods: ["GET"],
              protocolName: .http,
              targetServiceName: "api",
              targetServiceUUIDs:
                backends.map(\.serviceUUID).sorted(),
              targetPort: backend.port,
              backends: backends
            )
          ]
        )
      ]
    )
    defer { broker.remove(identity: identity()) }

    XCTAssertTrue(
      try request(
        port: ingressPort,
        request:
          "GET /v1 HTTP/1.1\r\n"
          + "Host: api.internal\r\n\r\n"
      ).hasSuffix("\r\n\r\nthird")
    )
    XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
  }

  func testSafeRequestFailsOverAfterBackendStaysSilent() throws {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let firstFinished = DispatchSemaphore(value: 0)
    let thirdFinished = DispatchSemaphore(value: 0)
    serveStallThenRespond(
      backend.descriptor,
      response: response(body: "third"),
      stallMilliseconds: 2_000,
      firstFinished: firstFinished,
      responseFinished: thirdFinished
    )

    let backends = [
      ProjectIngressBackend(
        serviceUUID:
          "00000000-0000-4000-8000-000000000001",
        address: "127.0.0.1",
        port: backend.port
      ),
      ProjectIngressBackend(
        serviceUUID:
          "00000000-0000-4000-8000-000000000002",
        address: "127.0.0.2",
        port: backend.port
      ),
      ProjectIngressBackend(
        serviceUUID:
          "00000000-0000-4000-8000-000000000003",
        address: "127.0.0.1",
        port: backend.port
      ),
    ]
    let ingressPort = try availablePort()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: identity(),
      bindings: [
        ProjectIngressListenerBinding(
          name: "api",
          bindAddress: "127.0.0.1",
          port: ingressPort,
          exposure: .localhost,
          routes: [
            ProjectIngressRouteBinding(
              hostname: "api.internal",
              pathPrefix: "/v1",
              methods: ["GET"],
              protocolName: .http,
              targetServiceName: "api",
              targetServiceUUIDs:
                backends.map(\.serviceUUID).sorted(),
              targetPort: backend.port,
              backends: backends
            )
          ]
        )
      ]
    )
    defer { broker.remove(identity: identity()) }

    XCTAssertTrue(
      try request(
        port: ingressPort,
        request:
          "GET /v1 HTTP/1.1\r\n"
          + "Host: api.internal\r\n\r\n"
      ).hasSuffix("\r\n\r\nthird")
    )
    XCTAssertEqual(
      firstFinished.wait(timeout: .now() + 2),
      .success
    )
    XCTAssertEqual(
      thirdFinished.wait(timeout: .now() + 2),
      .success
    )
  }

  func testUnsafeRequestDoesNotReplayAfterBackendAccepts() throws {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let retried = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    serveCloseAndDetectRetry(
      backend.descriptor,
      retried: retried,
      finished: finished
    )
    let backends = [
      ProjectIngressBackend(
        serviceUUID:
          "00000000-0000-4000-8000-000000000001",
        address: "127.0.0.1",
        port: backend.port
      ),
      ProjectIngressBackend(
        serviceUUID:
          "00000000-0000-4000-8000-000000000002",
        address: "127.0.0.1",
        port: backend.port
      ),
    ]
    let ingressPort = try availablePort()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: identity(),
      bindings: [
        ProjectIngressListenerBinding(
          name: "api",
          bindAddress: "127.0.0.1",
          port: ingressPort,
          exposure: .localhost,
          routes: [
            ProjectIngressRouteBinding(
              hostname: "api.internal",
              pathPrefix: "/v1",
              methods: ["POST"],
              protocolName: .http,
              targetServiceName: "api",
              targetServiceUUIDs:
                backends.map(\.serviceUUID).sorted(),
              targetPort: backend.port,
              backends: backends
            )
          ]
        )
      ]
    )
    defer { broker.remove(identity: identity()) }

    let response = try request(
      port: ingressPort,
      request:
        "POST /v1 HTTP/1.1\r\n"
        + "Host: api.internal\r\n"
        + "Content-Length: 0\r\n\r\n"
    )
    XCTAssertTrue(
      response.hasPrefix("HTTP/1.1 502 Bad Gateway"),
      response
    )
    XCTAssertEqual(
      finished.wait(timeout: .now() + 2),
      .success
    )
    XCTAssertEqual(
      retried.wait(timeout: .now()),
      .timedOut
    )
  }

  func testMultiListenerReloadPublishesOneImmutableGeneration() throws {
    let oldFirst = try makeServer()
    let oldSecond = try makeServer()
    let newFirst = try makeServer()
    let newSecond = try makeServer()
    defer {
      Darwin.close(oldFirst.descriptor)
      Darwin.close(oldSecond.descriptor)
      Darwin.close(newFirst.descriptor)
      Darwin.close(newSecond.descriptor)
    }
    let oldFirstFinished = DispatchSemaphore(value: 0)
    let oldSecondFinished = DispatchSemaphore(value: 0)
    let newFirstFinished = DispatchSemaphore(value: 0)
    let newSecondFinished = DispatchSemaphore(value: 0)
    serveOnce(
      oldFirst.descriptor,
      response: response(body: "old-first"),
      finished: oldFirstFinished
    )
    serveOnce(
      oldSecond.descriptor,
      response: response(body: "old-second"),
      finished: oldSecondFinished
    )
    serveOnce(
      newFirst.descriptor,
      response: response(body: "new-first"),
      finished: newFirstFinished
    )
    serveOnce(
      newSecond.descriptor,
      response: response(body: "new-second"),
      finished: newSecondFinished
    )

    let firstPort = try availablePort()
    let secondPort = try availablePort()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: identity(),
      bindings: [
        binding(
          name: "first",
          port: firstPort,
          backendPort: oldFirst.port
        ),
        binding(
          name: "second",
          port: secondPort,
          backendPort: oldSecond.port
        ),
      ]
    )
    defer { broker.remove(identity: identity()) }
    XCTAssertTrue(
      try request(
        port: firstPort,
        request:
          "GET /v1 HTTP/1.1\r\n" + "Host: api.internal\r\n\r\n"
      ).hasSuffix("\r\n\r\nold-first")
    )
    XCTAssertTrue(
      try request(
        port: secondPort,
        request:
          "GET /v1 HTTP/1.1\r\n" + "Host: api.internal\r\n\r\n"
      ).hasSuffix("\r\n\r\nold-second")
    )

    _ = try broker.apply(
      identity: identity(),
      bindings: [
        binding(
          name: "first",
          port: firstPort,
          backendPort: newFirst.port
        ),
        binding(
          name: "second",
          port: secondPort,
          backendPort: newSecond.port
        ),
      ]
    )
    XCTAssertTrue(
      try request(
        port: firstPort,
        request:
          "GET /v1 HTTP/1.1\r\n" + "Host: api.internal\r\n\r\n"
      ).hasSuffix("\r\n\r\nnew-first")
    )
    XCTAssertTrue(
      try request(
        port: secondPort,
        request:
          "GET /v1 HTTP/1.1\r\n" + "Host: api.internal\r\n\r\n"
      ).hasSuffix("\r\n\r\nnew-second")
    )
    for finished in [
      oldFirstFinished,
      oldSecondFinished,
      newFirstFinished,
      newSecondFinished,
    ] {
      XCTAssertEqual(
        finished.wait(timeout: .now() + 2),
        .success
      )
    }
  }

  func testRemovalDrainsActiveWebSocketBeforeReturning() throws {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let backendReady = DispatchSemaphore(value: 0)
    let backendClosed = DispatchSemaphore(value: 0)
    serveWebSocketUntilClosed(
      backend.descriptor,
      ready: backendReady,
      closed: backendClosed
    )

    let ingressPort = try availablePort()
    let activeIdentity = identity()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [
        binding(
          port: ingressPort,
          backendPort: backend.port,
          protocolName: .websocket
        )
      ]
    )

    let client = try openWebSocket(port: ingressPort)
    XCTAssertEqual(
      backendReady.wait(timeout: .now() + 2),
      .success
    )
    let removed = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
      broker.remove(identity: activeIdentity)
      removed.signal()
    }
    XCTAssertEqual(
      removed.wait(timeout: .now() + 0.2),
      .timedOut
    )

    Darwin.close(client)
    XCTAssertEqual(
      removed.wait(timeout: .now() + 2),
      .success
    )
    XCTAssertEqual(
      backendClosed.wait(timeout: .now() + 2),
      .success
    )
    XCTAssertFalse(broker.hasActiveBindings)
  }

  func testRemovalForcesBoundedCleanupOfStuckWebSocket() throws {
    let backend = try makeServer()
    defer { Darwin.close(backend.descriptor) }
    let backendReady = DispatchSemaphore(value: 0)
    let backendClosed = DispatchSemaphore(value: 0)
    serveWebSocketUntilClosed(
      backend.descriptor,
      ready: backendReady,
      closed: backendClosed
    )

    let ingressPort = try availablePort()
    let activeIdentity = identity()
    let broker = NetworkHelperIngressBroker()
    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [
        binding(
          port: ingressPort,
          backendPort: backend.port,
          protocolName: .websocket
        )
      ]
    )

    let client = try openWebSocket(port: ingressPort)
    defer { Darwin.close(client) }
    XCTAssertEqual(
      backendReady.wait(timeout: .now() + 2),
      .success
    )
    let started = Date()
    broker.remove(identity: activeIdentity)
    let duration = Date().timeIntervalSince(started)

    XCTAssertGreaterThanOrEqual(duration, 1.5)
    XCTAssertLessThan(duration, 3.5)
    XCTAssertTrue(
      waitForReadable(client, milliseconds: 1_000)
    )
    var byte: UInt8 = 0
    XCTAssertEqual(Darwin.recv(client, &byte, 1, 0), 0)
    XCTAssertEqual(
      backendClosed.wait(timeout: .now() + 2),
      .success
    )
    XCTAssertFalse(broker.hasActiveBindings)
  }

  func testRejectsSmugglingTraversalAndOversizedHeaders() throws {
    let smuggling = Data(
      "GET / HTTP/1.1\r\nHost: api.internal\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
    XCTAssertThrowsError(
      try NetworkHelperIngressHTTPParser.parse(headerData: smuggling, body: Data()))

    let traversal = Data("GET /%2e%2e/private HTTP/1.1\r\nHost: api.internal\r\n\r\n".utf8)
    XCTAssertThrowsError(
      try NetworkHelperIngressHTTPParser.parse(headerData: traversal, body: Data()))

    let oversized = Data(
      "GET / HTTP/1.1\r\nHost: api.internal\r\nX-Long: \(String(repeating: "a", count: NetworkHelperProtocolV1.maximumIngressHeaderBytes))\r\n\r\n"
        .utf8
    )
    XCTAssertThrowsError(
      try NetworkHelperIngressHTTPParser.parse(headerData: oversized, body: Data()))
  }

  func testRemovalClosesOnlyOwnedListener() throws {
    let broker = NetworkHelperIngressBroker()
    let port = try availablePort()
    let identity = identity()
    _ = try broker.apply(
      identity: identity,
      bindings: [binding(port: port, backendPort: 8_080)]
    )
    XCTAssertNotNil(try? connect(port: port))
    broker.remove(identity: identity)
    usleep(100_000)
    XCTAssertThrowsError(try connect(port: port))
    XCTAssertFalse(broker.hasActiveBindings)
  }

  func testAccessLogIsBoundedAndOmitsRequestSecrets() throws {
    let broker = NetworkHelperIngressBroker()
    let port = try availablePort()
    let activeIdentity = identity()
    _ = try broker.apply(
      identity: activeIdentity,
      bindings: [
        binding(
          port: port,
          backendPort: 8_080,
          backends: []
        )
      ]
    )
    defer { broker.remove(identity: activeIdentity) }

    let secret = "do-not-record-this-token"
    for _
      in 0...NetworkHelperProtocolV1
      .maximumIngressAccessLogEntries
    {
      let response = try request(
        port: port,
        request:
          "GET /v1?token=\(secret) HTTP/1.1\r\n" + "Host: api.internal\r\n"
          + "Authorization: Bearer \(secret)\r\n\r\n"
      )
      XCTAssertTrue(
        response.hasPrefix(
          "HTTP/1.1 503 Service Unavailable"
        )
      )
    }

    let entries = broker.accessLog(identity: activeIdentity)
    XCTAssertEqual(
      entries.count,
      NetworkHelperProtocolV1.maximumIngressAccessLogEntries
    )
    XCTAssertTrue(
      entries.allSatisfy {
        $0.listenerName == "api" && $0.method == "GET" && $0.routeHostname == "api.internal"
          && $0.routePathPrefix == "/v1" && $0.protocolName == .http && $0.targetServiceUUID == nil
          && $0.outcome == .unavailable && $0.durationMilliseconds >= 0
      })
    let encoded = try JSONEncoder().encode(entries)
    let text = try XCTUnwrap(String(data: encoded, encoding: .utf8))
    XCTAssertFalse(text.contains(secret))
    XCTAssertFalse(text.contains("authorization"))

    broker.remove(identity: activeIdentity)
    XCTAssertTrue(broker.accessLog(identity: activeIdentity).isEmpty)
  }

  private func identity(project: String? = nil) -> NetworkHelperDNSIdentity {
    NetworkHelperDNSIdentity(
      projectUUID: project ?? projectUUID,
      dnsUUID: dnsUUID,
      generation: 1,
      fencingToken: "33333333-3333-4333-8333-333333333333"
    )
  }

  private func binding(
    name: String = "api",
    port: Int,
    backendPort: Int,
    backends: [ProjectIngressBackend]? = nil,
    protocolName: HostwrightIngressRouteProtocol = .http,
    certificate: String? = nil,
    clusterTarget: ProjectClusterServiceTarget? = nil,
    methods: [String] = ["GET"]
  ) -> ProjectIngressListenerBinding {
    let resolvedBackends =
      backends ?? [
        ProjectIngressBackend(
          serviceUUID: projectUUID,
          address: "127.0.0.1",
          port: backendPort
        )
      ]
    return ProjectIngressListenerBinding(
      name: name,
      bindAddress: "127.0.0.1",
      port: port,
      exposure: .localhost,
      certificate: certificate,
      routes: [
        ProjectIngressRouteBinding(
          hostname: "api.internal",
          pathPrefix: "/v1",
          methods: methods,
          protocolName: protocolName,
          targetServiceName: "api",
          targetServiceUUIDs: [projectUUID],
          targetPort: backendPort,
          backends: resolvedBackends,
          clusterTarget: clusterTarget
        )
      ]
    )
  }

  private func cleanup(
    store: CertificateIdentityStore,
    scope: CertificateIdentityScope,
    handle: CertificateIdentityHandle
  ) {
    guard let issuer = handle.metadata.issuerCertificateSHA256 else {
      return
    }
    try? store.cleanupManagedIdentity(
      scope: scope,
      expectedLeafSHA256:
        handle.metadata.certificateSHA256,
      expectedIssuerSHA256: issuer
    )
  }
}

private func response(body: String) -> String {
  "HTTP/1.1 200 OK\r\n" + "content-length: \(body.utf8.count)\r\n" + "connection: close\r\n\r\n"
    + body
}

private func openWebSocket(port: Int) throws -> Int32 {
  let descriptor = try connect(port: port)
  let request =
    "GET /v1 HTTP/1.1\r\n" + "Host: api.internal\r\n" + "Connection: Upgrade\r\n"
    + "Upgrade: websocket\r\n" + "Sec-WebSocket-Version: 13\r\n"
    + "Sec-WebSocket-Key: MDEyMzQ1Njc4OWFiY2RlZg==\r\n\r\n"
  let sent = request.withCString { pointer in
    Darwin.send(descriptor, pointer, strlen(pointer), 0)
  }
  guard sent == request.utf8.count,
    waitForReadable(descriptor, milliseconds: 5_000),
    String(
      data: receiveUntilHeaders(descriptor),
      encoding: .utf8
    )?.hasPrefix(
      "HTTP/1.1 101 Switching Protocols"
    ) == true
  else {
    Darwin.close(descriptor)
    throw NetworkHelperError.ioFailure
  }
  return descriptor
}

private func serveWebSocketUntilClosed(
  _ listener: Int32,
  ready: DispatchSemaphore,
  closed: DispatchSemaphore
) {
  DispatchQueue.global(qos: .userInitiated).async {
    defer { closed.signal() }
    guard waitForReadable(listener, milliseconds: 5_000)
    else {
      return
    }
    let connection = Darwin.accept(listener, nil, nil)
    guard connection >= 0 else { return }
    defer { Darwin.close(connection) }
    _ = receiveUntilHeaders(connection)
    let response =
      "HTTP/1.1 101 Switching Protocols\r\n" + "upgrade: websocket\r\n"
      + "connection: upgrade\r\n\r\n"
    let sent = response.withCString { pointer in
      Darwin.send(connection, pointer, strlen(pointer), 0)
    }
    guard sent == response.utf8.count else { return }
    ready.signal()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while true {
      let count = Darwin.recv(
        connection,
        &buffer,
        buffer.count,
        0
      )
      if count == 0 { return }
      if count < 0, errno == EINTR { continue }
      if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
        continue
      }
      guard count > 0 else { return }
    }
  }
}

private func serveOnce(
  _ listener: Int32,
  response: String,
  finished: DispatchSemaphore
) {
  DispatchQueue.global(qos: .userInitiated).async {
    defer { finished.signal() }
    guard waitForReadable(listener, milliseconds: 5_000) else { return }
    let connection = Darwin.accept(listener, nil, nil)
    guard connection >= 0 else { return }
    defer { Darwin.close(connection) }
    _ = receiveUntilHeaders(connection)
    _ = response.withCString { pointer in
      Darwin.send(connection, pointer, strlen(pointer), 0)
    }
  }
}

private func serveStallThenRespond(
  _ listener: Int32,
  response: String,
  stallMilliseconds: UInt32,
  firstFinished: DispatchSemaphore,
  responseFinished: DispatchSemaphore
) {
  DispatchQueue.global(qos: .userInitiated).async {
    defer { responseFinished.signal() }
    for attempt in 0..<2 {
      guard waitForReadable(listener, milliseconds: 5_000)
      else {
        return
      }
      let connection = Darwin.accept(listener, nil, nil)
      guard connection >= 0 else { return }
      _ = receiveUntilHeaders(connection)
      if attempt == 0 {
        firstFinished.signal()
        usleep(stallMilliseconds * 1_000)
        Darwin.close(connection)
        continue
      }
      _ = response.withCString { pointer in
        Darwin.send(connection, pointer, strlen(pointer), 0)
      }
      Darwin.close(connection)
    }
  }
}

private func serveCloseAndDetectRetry(
  _ listener: Int32,
  retried: DispatchSemaphore,
  finished: DispatchSemaphore
) {
  DispatchQueue.global(qos: .userInitiated).async {
    defer { finished.signal() }
    guard waitForReadable(listener, milliseconds: 5_000)
    else {
      return
    }
    let first = Darwin.accept(listener, nil, nil)
    guard first >= 0 else { return }
    _ = receiveUntilHeaders(first)
    Darwin.close(first)

    guard waitForReadable(listener, milliseconds: 500)
    else {
      return
    }
    let second = Darwin.accept(listener, nil, nil)
    if second >= 0 {
      retried.signal()
      Darwin.close(second)
    }
  }
}

private func serveOneRequestAndDetectSecond(
  _ listener: Int32,
  firstReceived: DispatchSemaphore,
  inspectSecond: DispatchSemaphore,
  secondReceived: DispatchSemaphore,
  finished: DispatchSemaphore
) {
  DispatchQueue.global(qos: .userInitiated).async {
    defer { finished.signal() }
    guard waitForReadable(listener, milliseconds: 5_000)
    else {
      return
    }
    let connection = Darwin.accept(listener, nil, nil)
    guard connection >= 0 else { return }
    defer { Darwin.close(connection) }
    guard !receiveUntilHeaders(connection).isEmpty else {
      return
    }
    let response =
      "HTTP/1.1 200 OK\r\n"
      + "content-length: 2\r\n"
      + "connection: keep-alive\r\n\r\nok"
    guard
      response.withCString({
        Darwin.send(
          connection,
          $0,
          strlen($0),
          0
        )
      }) == response.utf8.count
    else {
      return
    }
    firstReceived.signal()
    guard
      inspectSecond.wait(timeout: .now() + 2)
        == .success,
      waitForReadable(
        connection,
        milliseconds: 500
      )
    else {
      return
    }
    var buffer = [UInt8](
      repeating: 0,
      count: 4_096
    )
    if Darwin.recv(
      connection,
      &buffer,
      buffer.count,
      0
    ) > 0 {
      secondReceived.signal()
    }
  }
}

private func scopedIngressResponse(_ body: String) -> String {
  "HTTP/1.1 200 OK\r\ncontent-length: \(body.utf8.count)\r\nconnection: close\r\n\r\n\(body)"
}

private func serveMany(
  _ listener: Int32,
  count: Int,
  response: String,
  finished: DispatchSemaphore
) {
  DispatchQueue.global(qos: .userInitiated).async {
    defer { finished.signal() }
    for _ in 0..<count {
      guard
        waitForReadable(
          listener,
          milliseconds: 5_000
        )
      else {
        return
      }
      let connection = Darwin.accept(listener, nil, nil)
      guard connection >= 0 else { return }
      _ = receiveUntilHeaders(connection)
      _ = response.withCString { pointer in
        Darwin.send(
          connection,
          pointer,
          strlen(pointer),
          0
        )
      }
      Darwin.close(connection)
    }
  }
}

private enum TestTLSRequestError: Error {
  case connectionStartFailed
  case requestSendFailed
  case emptyResponse
}

private func tlsRequest(
  port: Int,
  serverName: String,
  trustAnchor: SecCertificate,
  clientIdentity: CertificateIdentityHandle? = nil,
  request: String
) throws -> String {
  let options = NWProtocolTLS.Options()
  sec_protocol_options_set_min_tls_protocol_version(
    options.securityProtocolOptions,
    .TLSv13
  )
  sec_protocol_options_set_max_tls_protocol_version(
    options.securityProtocolOptions,
    .TLSv13
  )
  sec_protocol_options_set_tls_server_name(
    options.securityProtocolOptions,
    serverName
  )
  if let clientIdentity {
    let wireIdentity: sec_identity_t?
    if clientIdentity.certificateChain.isEmpty {
      wireIdentity = sec_identity_create(
        clientIdentity.identity
      )
    } else {
      wireIdentity = sec_identity_create_with_certificates(
        clientIdentity.identity,
        clientIdentity.certificateChain as CFArray
      )
    }
    guard let wireIdentity else {
      throw NetworkHelperError.invalidCertificate
    }
    sec_protocol_options_set_local_identity(
      options.securityProtocolOptions,
      wireIdentity
    )
  }
  let verifyQueue = DispatchQueue(
    label: "dev.hostwright.tests.tls-verify"
  )
  sec_protocol_options_set_verify_block(
    options.securityProtocolOptions,
    { _, wireTrust, completion in
      let trust = sec_trust_copy_ref(wireTrust)
        .takeRetainedValue()
      SecTrustSetPolicies(
        trust,
        SecPolicyCreateSSL(
          true,
          serverName as CFString
        )
      )
      SecTrustSetAnchorCertificates(
        trust,
        [trustAnchor] as CFArray
      )
      SecTrustSetAnchorCertificatesOnly(trust, true)
      var error: CFError?
      completion(
        SecTrustEvaluateWithError(trust, &error)
      )
    },
    verifyQueue
  )
  let parameters = NWParameters(
    tls: options,
    tcp: NWProtocolTCP.Options()
  )
  let connection = NWConnection(
    host: "127.0.0.1",
    port: try XCTUnwrap(
      NWEndpoint.Port(rawValue: UInt16(port))
    ),
    using: parameters
  )
  let tls = NetworkHelperTLSConnection(
    connection: connection,
    label: "test-client"
  )
  guard tls.start(timeoutMilliseconds: 5_000) else {
    tls.cancel()
    throw TestTLSRequestError.connectionStartFailed
  }
  defer { tls.cancel() }
  guard
    tls.send(
      Data(request.utf8),
      timeoutMilliseconds: 5_000
    )
  else {
    throw TestTLSRequestError.requestSendFailed
  }

  var response = Data()
  while response.count <= NetworkHelperProtocolV1.maximumIngressHeaderBytes
    + NetworkHelperProtocolV1.maximumIngressBodyBytes
  {
    guard
      let data = tls.receive(
        maximumLength: 64 * 1_024,
        timeoutMilliseconds: 5_000
      )
    else {
      break
    }
    if data.isEmpty { continue }
    response.append(data)
  }
  guard
    let value = String(data: response, encoding: .utf8),
    !value.isEmpty
  else {
    throw TestTLSRequestError.emptyResponse
  }
  return value
}

private func request(port: Int, request: String) throws -> String {
  guard let value = String(data: try requestBytes(port: port, request: request), encoding: .utf8) else {
    throw NetworkHelperError.ioFailure
  }
  return value
}

private func requestBytes(port: Int, request: String) throws -> Data {
  let descriptor = try connect(port: port)
  defer { Darwin.close(descriptor) }
  let sent = request.withCString { pointer in
    Darwin.send(descriptor, pointer, strlen(pointer), 0)
  }
  guard sent == request.utf8.count,
    waitForReadable(descriptor, milliseconds: 5_000)
  else {
    throw NetworkHelperError.ioFailure
  }
  return try readToEOF(descriptor)
}

private func availablePort() throws -> Int {
  let listener = try makeServer()
  defer { Darwin.close(listener.descriptor) }
  return listener.port
}

private func makeServer() throws -> (descriptor: Int32, port: Int) {
  let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
  guard descriptor >= 0 else { throw NetworkHelperError.bindingUnavailable }
  var address = sockaddr_in()
  address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  address.sin_family = sa_family_t(AF_INET)
  address.sin_port = 0
  guard "127.0.0.1".withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else {
    Darwin.close(descriptor)
    throw NetworkHelperError.bindingUnavailable
  }
  let bound = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
  guard bound == 0, Darwin.listen(descriptor, 8) == 0 else {
    Darwin.close(descriptor)
    throw NetworkHelperError.bindingUnavailable
  }
  var actual = sockaddr_in()
  var length = socklen_t(MemoryLayout<sockaddr_in>.size)
  guard
    withUnsafeMutablePointer(
      to: &actual,
      {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          getsockname(descriptor, $0, &length)
        }
      }) == 0
  else {
    Darwin.close(descriptor)
    throw NetworkHelperError.bindingUnavailable
  }
  return (descriptor, Int(in_port_t(bigEndian: actual.sin_port)))
}

private func connect(port: Int) throws -> Int32 {
  let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
  guard descriptor >= 0 else { throw NetworkHelperError.bindingUnavailable }
  var address = sockaddr_in()
  address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  address.sin_family = sa_family_t(AF_INET)
  address.sin_port = in_port_t(port).bigEndian
  guard "127.0.0.1".withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else {
    Darwin.close(descriptor)
    throw NetworkHelperError.bindingUnavailable
  }
  let result = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
  guard result == 0 else {
    Darwin.close(descriptor)
    throw NetworkHelperError.bindingUnavailable
  }
  return descriptor
}

private func receiveUntilHeaders(_ descriptor: Int32) -> Data {
  var received = Data()
  var buffer = [UInt8](repeating: 0, count: 4_096)
  while received.range(of: Data("\r\n\r\n".utf8)) == nil,
    received.count < 64 * 1_024
  {
    let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
    guard count > 0 else { break }
    received.append(contentsOf: buffer[0..<count])
  }
  return received
}

private func readToEOF(_ descriptor: Int32) throws -> Data {
  var response = Data()
  var buffer = [UInt8](repeating: 0, count: 4_096)
  while true {
    let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
    if count == 0 { break }
    if count < 0, errno == EINTR { continue }
    guard count > 0 else { throw NetworkHelperError.ioFailure }
    response.append(contentsOf: buffer[0..<count])
  }
  return response
}

private func waitForReadable(_ descriptor: Int32, milliseconds: Int32) -> Bool {
  var value = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
  return Darwin.poll(&value, 1, milliseconds) > 0
}
