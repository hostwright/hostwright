import Foundation
import XCTest

@testable import HostwrightControlPlane
@testable import HostwrightPolicy
@testable import HostwrightState

final class RBACAuthorizationEngineTests: XCTestCase {
  private let createdAt = "2026-08-02T20:00:00Z"
  private let evaluationDate = ISO8601DateFormatter().date(from: "2026-08-02T20:30:00Z")!
  private let expiryDate = "2026-08-02T21:00:00Z"
  private let profileHash = String(repeating: "a", count: 64)

  func testFrozenDefaultMatrixAndInheritedRolesAuthorizeOnlyTheirExactCapabilities() throws {
    try withSystem(subjects: ["viewer", "operator", "maintainer", "security"]) {
      repository, engine in
      let roles = try repository.listRoles()
      XCTAssertEqual(roles.map(\.roleID), DefaultRole.allCases.map(\.rawValue).sorted())
      XCTAssertTrue(roles.allSatisfy { $0.builtIn && $0.generation == 1 && $0.createdBySubjectID == nil })
      XCTAssertEqual(
        roles.map(\.definition),
        try RBACRepository.defaultRoles(timestamp: createdAt).map(\.definition))

      try bind("viewer", role: "viewer", id: "viewer-role", repository: repository)
      try bind("operator", role: "operator", id: "operator-role", repository: repository)
      try bind("maintainer", role: "maintainer", id: "maintainer-role", repository: repository)
      try bind("security", role: "security-admin", id: "security-role", repository: repository)

      XCTAssertAllowed(engine, subject: "viewer", request: request("status"), rules: ["builtin.viewer.viewer.allow"])
      XCTAssertAllowed(engine, subject: "viewer", request: request("events"), rules: ["builtin.viewer.viewer.allow"])
      XCTAssertDenied(engine, subject: "viewer", request: request("up"), reason: "authorization.no-allow")
      XCTAssertDenied(engine, subject: "viewer", request: request("plan"), reason: "authorization.no-allow")

      XCTAssertAllowed(engine, subject: "operator", request: request("status"), rules: ["builtin.operator.viewer.allow"])
      XCTAssertAllowed(engine, subject: "operator", request: request("up"), rules: ["builtin.operator.operator.allow"])
      XCTAssertDenied(engine, subject: "operator", request: request("update"), reason: "authorization.no-allow")

      XCTAssertAllowed(engine, subject: "maintainer", request: request("status"), rules: ["builtin.maintainer.viewer.allow"])
      XCTAssertAllowed(engine, subject: "maintainer", request: request("up"), rules: ["builtin.maintainer.operator.allow"])
      XCTAssertAllowed(engine, subject: "maintainer", request: request("update"), rules: ["builtin.maintainer.maintainer.allow"])

      XCTAssertAllowed(engine, subject: "security", request: request("audit.verify"), rules: ["builtin.security-admin.security-admin.allow"])
      XCTAssertAllowed(engine, subject: "security", request: request("rbac.role.create"), rules: ["builtin.security-admin.security-admin.allow"])
      XCTAssertDenied(engine, subject: "security", request: request("up"), reason: "authorization.no-allow")
    }
  }

  func testNoBindingDefaultsToDenyAndUnknownOperationsRequireOwnerAdmin() throws {
    try withSystem(subjects: ["unbound", "security"]) { repository, engine in
      try bind("security", role: "security-admin", id: "security-role", repository: repository)

      XCTAssertDenied(engine, subject: "unbound", request: request("status"), reason: "authorization.no-allow")
      XCTAssertDenied(engine, subject: "security", request: request("future.unknown"), reason: "authorization.no-allow")
      XCTAssertAllowed(engine, subject: "owner", request: request("future.unknown"), rules: ["builtin.owner.owner.allow"])
    }
  }

  func testCLIImageRegistryAndVolumeMutationsNeverInheritViewerReadCapabilities() throws {
    try withSystem(subjects: ["viewer"]) { repository, engine in
      try bind("viewer", role: "viewer", id: "viewer-role", repository: repository)

      let mutations: [(operation: String, subcommand: String)] = [
        ("image", "pull"), ("image", "push"), ("image", "tag"),
        ("image", "load"), ("image", "save"), ("image", "build"),
        ("image", "delete"), ("image", "prune"), ("image", "cache.prune"),
        ("image", "pin"), ("image", "unpin"),
        ("registry", "login"), ("registry", "logout"),
        ("registry", "referrers.discover"), ("registry", "referrers.fetch"),
        ("registry", "referrers.publish"), ("registry", "referrers.copy"),
        ("registry", "referrers.retain"), ("registry", "referrers.release"),
        ("registry", "referrers.prune"), ("registry", "referrers.resume"),
        ("registry", "trust.verify"), ("registry", "trust.grant-exception"),
        ("registry", "trust.revoke-exception"),
        ("registry", "sbom.generate"), ("registry", "sbom.ingest"),
        ("registry", "sbom.export"), ("registry", "sbom.resume"),
        ("registry", "vulnerability.evaluate"),
        ("registry", "vulnerability.grant-exception"),
        ("registry", "vulnerability.revoke-exception"), ("registry", "vulnerability.resume"),
        ("registry", "provenance.generate"), ("registry", "provenance.verify"),
        ("registry", "provenance.resume"),
        ("volume", "recover"), ("volume", "delete"), ("volume", "prune"),
        ("volume", "snapshot.create"), ("volume", "snapshot.retain"),
        ("volume", "snapshot.export"), ("volume", "snapshot.restore"),
        ("volume", "snapshot.delete"), ("volume", "backup.create"),
        ("volume", "backup.retain"), ("volume", "backup.restore"),
        ("volume", "backup.delete"),
      ]

      for mutation in mutations {
        XCTAssertDenied(
          engine, subject: "viewer",
          request: request(
            mutation.operation,
            body: body(subcommand: mutation.subcommand, mutating: true)),
          reason: "authorization.no-allow")
      }
    }
  }

  func testCLIImageRegistryAndVolumeReadsRetainViewerLeastPrivilege() throws {
    try withSystem(subjects: ["viewer"]) { repository, engine in
      try bind("viewer", role: "viewer", id: "viewer-role", repository: repository)

      let reads: [(operation: String, subcommand: String)] = [
        ("image", "status"), ("image", "inspect"), ("image", "cache.status"),
        ("image", "cache.list"), ("registry", "status"),
        ("registry", "referrers.status"), ("registry", "trust.status"),
        ("registry", "sbom.query"), ("registry", "vulnerability.status"),
        ("registry", "provenance.status"), ("volume", "status"), ("volume", "list"),
        ("volume", "inspect"), ("volume", "capacity"), ("volume", "health"),
        ("volume", "snapshot.list"), ("volume", "snapshot.inspect"),
        ("volume", "backup.list"), ("volume", "backup.inspect"), ("volume", "backup.verify"),
      ]

      for read in reads {
        XCTAssertAllowed(
          engine, subject: "viewer",
          request: request(read.operation, body: body(subcommand: read.subcommand)),
          rules: ["builtin.viewer.viewer.allow"])
      }
    }
  }

  func testRawLocalControlNestedOperationsCannotDowngradeMutationsToViewerReads() throws {
    try withSystem(subjects: ["viewer", "maintainer"]) { repository, engine in
      try bind("viewer", role: "viewer", id: "viewer-role", repository: repository)
      try bind(
        "maintainer", role: "maintainer", id: "maintainer-role", repository: repository)

      let mutations: [(operation: String, field: String, selector: String)] = [
        ("image", "imageOperation", "pull"),
        ("image", "imageOperation", "delete"),
        ("registry", "registryReferrerOperation", "publish"),
        ("registry", "registryTrustOperation", "verify"),
        ("registry", "registrySBOMOperation", "export"),
        ("registry", "registryVulnerabilityOperation", "grant-exception"),
        ("registry", "registryProvenanceOperation", "resume"),
        ("volume", "volumeOperation", "snapshot-create"),
        ("volume", "volumeOperation", "backup-restore"),
        ("volume", "volumeOperation", "delete"),
      ]
      for mutation in mutations {
        let nested = request(
          mutation.operation,
          body: .object([mutation.field: .string(mutation.selector)]))
        XCTAssertDenied(
          engine,
          subject: "viewer",
          request: nested,
          reason: "authorization.no-allow"
        )
        XCTAssertAllowed(
          engine,
          subject: "maintainer",
          request: nested,
          rules: ["builtin.maintainer.maintainer.allow"]
        )
      }
    }
  }

  func testRawLocalControlNestedReadOperationsRetainViewerLeastPrivilege() throws {
    try withSystem(subjects: ["viewer"]) { repository, engine in
      try bind("viewer", role: "viewer", id: "viewer-role", repository: repository)
      let reads: [(operation: String, field: String, selector: String)] = [
        ("image", "imageOperation", "inspect"),
        ("image", "imageOperation", "cache-status"),
        ("registry", "registryReferrerOperation", "status"),
        ("registry", "registrySBOMOperation", "query"),
        ("volume", "volumeOperation", "list"),
        ("volume", "volumeOperation", "backup-verify"),
      ]
      for read in reads {
        XCTAssertAllowed(
          engine,
          subject: "viewer",
          request: request(
            read.operation,
            body: .object([read.field: .string(read.selector)])),
          rules: ["builtin.viewer.viewer.allow"]
        )
      }
    }
  }

  func testRawLocalControlConflictingOrUnknownSelectorsFailClosed() throws {
    try withSystem(subjects: []) { _, engine in
      XCTAssertThrowsError(try engine.authorize(
        subject: subject("owner"),
        request: request(
          "registry",
          body: .object([
            "registryReferrerOperation": .string("status"),
            "registryTrustOperation": .string("status"),
          ])),
        at: evaluationDate
      ))
      XCTAssertThrowsError(try engine.authorize(
        subject: subject("owner"),
        request: request(
          "image",
          body: .object(["imageOperation": .string("future-operation")])),
        at: evaluationDate
      ))
    }
  }

  func testPlacementExplanationRequiresAProjectAndCannotRequestMutation() throws {
    let project = UUID().uuidString.lowercased()
    var fields: [String: ControlPlaneJSONValue] = [
      "authorizationProjectID": .string(project), "authorizationResourceID": .null,
      "commandOperation": .string("explain.placement"), "subcommand": .string("placement"), "mutating": .bool(false),
    ]
    let target = try RBACAuthorizationEngine.target(for: request("explain.placement", body: .object(fields)))
    XCTAssertEqual(target.projectIdentifier, project)
    XCTAssertEqual(target.resource, .project)
    XCTAssertEqual(target.verb, .get)
    fields["mutating"] = .bool(true)
    XCTAssertThrowsError(try RBACAuthorizationEngine.target(for: request("explain.placement", body: .object(fields))))
    fields["mutating"] = .bool(false)
    fields["authorizationProjectID"] = .null
    XCTAssertThrowsError(try RBACAuthorizationEngine.target(for: request("explain.placement", body: .object(fields))))
  }

  func testMalformedOrConflictingTargetFieldsFailClosedBeforePolicyEvaluation() throws {
    try withSystem(subjects: []) { _, engine in
      XCTAssertThrowsError(
        try engine.authorize(
          subject: subject("owner"), request: request("status", body: .string("project-a")),
          at: evaluationDate))
      XCTAssertThrowsError(
        try engine.authorize(
          subject: subject("owner"),
          request: request(
            "status",
            body: .object([
              "projectUUID": .string("project-a"),
              "projectID": .string("project-b"),
            ])),
          at: evaluationDate))
      XCTAssertThrowsError(
        try engine.authorize(
          subject: subject("owner"),
          request: request("status", body: .object(["projectUUID": .integer(7)])),
          at: evaluationDate))
    }
  }

  func testExplicitDenyOverridesAllowsWithDeterministicRuleExplanation() throws {
    try withSystem(subjects: ["member"]) { repository, engine in
      try createRole(
        "allow-role", rules: [
          rule("allow-z", effect: .allow, resources: [.service], verbs: [.start]),
          rule("allow-a", effect: .allow, resources: [.service], verbs: [.start]),
        ], repository: repository)
      try createRole(
        "deny-role", rules: [rule("deny-a", effect: .deny, resources: [.service], verbs: [.start])],
        repository: repository)
      try bind("member", role: "allow-role", id: "member-allow", repository: repository)

      XCTAssertAllowed(engine, subject: "member", request: request("start"), rules: ["allow-a", "allow-z"])

      try bind("member", role: "deny-role", id: "member-deny", repository: repository)
      XCTAssertDenied(
        engine, subject: "member", request: request("start"), reason: "authorization.explicit-deny",
        rules: ["deny-a"])
    }
  }

  func testProjectResourceAndANDOnlyConditionsConstrainAuthorization() throws {
    try withSystem(subjects: ["scoped"]) { repository, engine in
      try createRole(
        "conditional", rules: [
          rule(
            "conditional-start", effect: .allow, resources: [.service], verbs: [.start],
            scope: RBACScope(kind: .project, identifier: "project-a"),
            conditions: [
              RBACCondition(kind: .resource, value: "service-a"),
              RBACCondition(kind: .operation, value: "start"),
              RBACCondition(kind: .profileHash, value: profileHash),
              RBACCondition(kind: .expiresAt, value: expiryDate),
            ])
        ], repository: repository)
      try bind("scoped", role: "conditional", id: "conditional-binding", repository: repository)
      try createRole(
        "resource-binding", rules: [
          rule("resource-start", effect: .allow, resources: [.service], verbs: [.start])
        ], repository: repository)
      try bind(
        "scoped", role: "resource-binding", id: "resource-binding", scope: .init(kind: .resource, identifier: "service-b"),
        repository: repository)

      let expiringRequest = request(
        "start", body: body(project: "project-a", resource: "service-a", profile: profileHash))
      XCTAssertAllowed(
        engine, subject: "scoped", request: expiringRequest,
        rules: ["conditional-start"])
      let afterExpiry = try XCTUnwrap(
        ISO8601DateFormatter().date(from: "2026-08-02T21:00:01Z"))
      XCTAssertEqual(
        try engine.authorize(
          subject: subject("scoped"), request: expiringRequest, at: afterExpiry).effect,
        .deny)
      XCTAssertDenied(
        engine, subject: "scoped",
        request: request("start", body: body(project: "project-b", resource: "service-a", profile: profileHash)),
        reason: "authorization.no-allow")
      XCTAssertDenied(
        engine, subject: "scoped",
        request: request("start", body: body(project: "project-a", resource: "service-a", profile: String(repeating: "b", count: 64))),
        reason: "authorization.no-allow")
      XCTAssertAllowed(
        engine, subject: "scoped", request: request("start", body: body(resource: "service-b")),
        rules: ["resource-start"])
      XCTAssertDenied(
        engine, subject: "scoped", request: request("start", body: body(resource: "service-c")),
        reason: "authorization.no-allow")
    }
  }

  func testActiveDelegationWorksThenRevocationAndExpiryStopItImmediately() throws {
    try withSystem(subjects: ["delegate", "expired-delegate"]) { repository, engine in
      let active = RBACDelegationRecord(
        delegationID: "active-operator", delegatorSubjectID: "owner", delegateSubjectID: "delegate",
        roleIDs: ["operator"], delegatedRules: [], scope: .init(kind: .global), expiresAt: expiryDate,
        createdAt: createdAt, updatedAt: createdAt)
      let expired = RBACDelegationRecord(
        delegationID: "expired-operator", delegatorSubjectID: "owner", delegateSubjectID: "expired-delegate",
        roleIDs: ["operator"], delegatedRules: [], scope: .init(kind: .global), expiresAt: "2026-08-02T20:15:00Z",
        createdAt: createdAt, updatedAt: createdAt)
      _ = try repository.createDelegation(active)
      _ = try repository.createDelegation(expired)

      let delegatedRequest = request("start")
      XCTAssertAllowed(
        engine, subject: "delegate", request: delegatedRequest,
        rules: ["builtin.operator.operator.allow"])
      let afterExpiry = try XCTUnwrap(
        ISO8601DateFormatter().date(from: "2026-08-02T21:00:01Z"))
      XCTAssertEqual(
        try engine.authorize(
          subject: subject("delegate"), request: delegatedRequest, at: afterExpiry).effect,
        .deny)
      XCTAssertDenied(engine, subject: "expired-delegate", request: request("start"), reason: "authorization.no-allow")

      _ = try repository.revokeDelegation(
        id: "active-operator", expectedGeneration: 1, revokedAt: "2026-08-02T20:31:00Z")
      XCTAssertDenied(engine, subject: "delegate", request: request("start"), reason: "authorization.no-allow")
    }
  }

  func testDecisionCacheInvalidatesForBindingRoleAndDelegationChangesWithoutRestart() throws {
    try withSystem(subjects: ["member", "delegate"]) { repository, engine in
      let status = request("status")
      XCTAssertDenied(engine, subject: "member", request: status, reason: "authorization.no-allow")
      try bind("member", role: "viewer", id: "member-viewer", repository: repository)
      XCTAssertAllowed(engine, subject: "member", request: status, rules: ["builtin.viewer.viewer.allow"])
      try repository.deleteBinding(id: "member-viewer", expectedGeneration: 1)
      XCTAssertDenied(engine, subject: "member", request: status, reason: "authorization.no-allow")

      try createRole(
        "mutable", rules: [rule("mutable-read", effect: .allow, resources: [.project], verbs: [.get])],
        repository: repository)
      try bind("member", role: "mutable", id: "member-mutable", repository: repository)
      XCTAssertAllowed(engine, subject: "member", request: status, rules: ["mutable-read"])
      let updated = RBACRoleRecord(
        roleID: "mutable", builtIn: false,
        rules: [rule("mutable-deny", effect: .deny, resources: [.project], verbs: [.get])],
        createdBySubjectID: "owner", createdAt: createdAt, updatedAt: "2026-08-02T20:31:00Z")
      _ = try repository.updateCustomRole(
        updated, expectedGeneration: 1, actorSubjectID: "owner", timestamp: "2026-08-02T20:31:00Z")
      XCTAssertDenied(
        engine, subject: "member", request: status, reason: "authorization.explicit-deny",
        rules: ["mutable-deny"])

      _ = try repository.createDelegation(
        RBACDelegationRecord(
          delegationID: "delegate-viewer", delegatorSubjectID: "owner", delegateSubjectID: "delegate",
          roleIDs: ["viewer"], delegatedRules: [], scope: .init(kind: .global), expiresAt: expiryDate,
          createdAt: createdAt, updatedAt: createdAt))
      XCTAssertAllowed(engine, subject: "delegate", request: status, rules: ["builtin.viewer.viewer.allow"])
      _ = try repository.revokeDelegation(
        id: "delegate-viewer", expectedGeneration: 1, revokedAt: "2026-08-02T20:31:00Z")
      XCTAssertDenied(engine, subject: "delegate", request: status, reason: "authorization.no-allow")
    }
  }

  func testHorizontalAndVerticalEscalationAttemptsDeny() throws {
    try withSystem(subjects: ["viewer", "project-member"]) { repository, engine in
      try bind("viewer", role: "viewer", id: "viewer-role", repository: repository)
      try bind(
        "project-member", role: "operator", id: "project-operator",
        scope: .init(kind: .project, identifier: "project-a"), repository: repository)

      XCTAssertDenied(engine, subject: "viewer", request: request("start"), reason: "authorization.no-allow")
      XCTAssertAllowed(
        engine, subject: "project-member", request: request("start", body: body(project: "project-a")),
        rules: ["builtin.operator.operator.allow"])
      XCTAssertDenied(
        engine, subject: "project-member", request: request("start", body: body(project: "project-b")),
        reason: "authorization.no-allow")
    }
  }

  func testStreamAuthorizationMapsWatchAndExecuteToExactProjectAndResourceScopes() throws {
    try withSystem(subjects: ["streamer"]) { repository, engine in
      try createRole(
        "stream-watch", rules: [
          rule(
            "observability-watch", resources: [.observability], verbs: [.watch]
          ),
          rule("runtime-execute", resources: [.runtime], verbs: [.execute]),
        ], repository: repository)
      try bind(
        "streamer", role: "stream-watch", id: "stream-project",
        scope: .init(kind: .project, identifier: "project-a"), repository: repository)
      try bind(
        "streamer", role: "stream-watch", id: "stream-resource",
        scope: .init(kind: .resource, identifier: "resource-a"), repository: repository)

      let projectAllowed = try engine.authorizeStream(
        subject: subject("streamer"),
        request: ControlStreamOpenRequest(
          source: .events,
          filter: .object(["projectID": .string("project-a")])
        ),
        at: evaluationDate)
      XCTAssertEqual(projectAllowed.effect, .allow)
      XCTAssertEqual(projectAllowed.ruleIdentifiers, ["observability-watch"])

      let projectDenied = try engine.authorizeStream(
        subject: subject("streamer"),
        request: ControlStreamOpenRequest(
          source: .events,
          filter: .object(["projectID": .string("project-b")])
        ),
        at: evaluationDate)
      XCTAssertEqual(projectDenied.effect, .deny)

      let resourceAllowed = try engine.authorizeStream(
        subject: subject("streamer"),
        request: ControlStreamOpenRequest(
          source: .exec,
          target: "resource-a",
          filter: .object([
            "serviceName": .string("api"),
            "arguments": .array([.string("/usr/bin/true")]),
          ]),
          requestID: "exec-resource-a",
          idempotencyKey: "exec-resource-a"
        ),
        at: evaluationDate)
      XCTAssertEqual(resourceAllowed.effect, .allow)
      XCTAssertEqual(resourceAllowed.ruleIdentifiers, ["runtime-execute"])

      let resourceDenied = try engine.authorizeStream(
        subject: subject("streamer"),
        request: ControlStreamOpenRequest(
          source: .exec,
          target: "resource-b",
          filter: .object([
            "serviceName": .string("api"),
            "arguments": .array([.string("/usr/bin/true")]),
          ]),
          requestID: "exec-resource-b",
          idempotencyKey: "exec-resource-b"
        ),
        at: evaluationDate)
      XCTAssertEqual(resourceDenied.effect, .deny)
    }
  }

  func testCordonRequiresTheDaemonBoundNodeAndCordonPermission() throws {
    try withSystem(subjects: ["viewer", "operator", "member"]) { repository, engine in
      let node = UUID().uuidString.lowercased()
      let neighbor = UUID().uuidString.lowercased()
      let scope = RBACScope(kind: .resource, identifier: node)
      try bind("viewer", role: "viewer", id: "cordon-viewer", repository: repository)
      try bind("operator", role: "operator", id: "cordon-operator", repository: repository)
      try createRole("node-cordon", rules: [
        rule("node-cordon", resources: [.clusterNode], verbs: [.cordon], scope: scope)
      ], repository: repository)
      try bind("member", role: "node-cordon", id: "scoped-cordon", scope: scope, repository: repository)
      for subcommand in ["cordon", "uncordon"] {
        let operation = "node.\(subcommand)"
        let fields: [String: ControlPlaneJSONValue] = [
          "commandOperation": .string(operation), "subcommand": .string(subcommand), "mutating": .bool(true),
          "authorizationProjectID": .null, "authorizationResourceID": .string(node)
        ]
        let valid = request(operation, body: .object(fields))
        XCTAssertEqual(try engine.authorize(subject: subject("operator"), request: valid, at: evaluationDate).effect, .allow)
        XCTAssertEqual(try engine.authorize(subject: subject("member"), request: valid, at: evaluationDate).effect, .allow)
        XCTAssertEqual(try engine.authorize(subject: subject("viewer"), request: valid, at: evaluationDate).effect, .deny)
        XCTAssertThrowsError(try engine.authorize(
          subject: subject("member"), request: valid, authoritativeResourceIdentifier: neighbor, at: evaluationDate
        ))
        var otherNode = fields
        otherNode["authorizationResourceID"] = .string(neighbor)
        XCTAssertEqual(try engine.authorize(
          subject: subject("member"), request: request(operation, body: .object(otherNode)), at: evaluationDate
        ).effect, .deny)
        var noTarget = fields
        noTarget["authorizationResourceID"] = .null
        XCTAssertThrowsError(try engine.authorize(
          subject: subject("member"), request: request(operation, body: .object(noTarget)), at: evaluationDate
        ))
      }
    }
  }

  func testClusterOperationsDenyByDefaultAndKeepResourceGrantsSeparate() throws {
    let members = ["unbound", "cluster-admin", "node-admin", "node-reader", "project-admin"]
    try withSystem(subjects: members) { repository, engine in
      let grants: [(String, RBACResource, [RBACVerb])] = [
        ("cluster-admin", .cluster, [.admin]),
        ("node-admin", .clusterNode, [.admin]),
        ("node-reader", .clusterNode, [.get, .list]),
        ("project-admin", .project, [.admin]),
      ]
      for (member, resource, verbs) in grants {
        let role = "\(member)-scoped"
        try createRole(role, rules: [rule(role, resources: [resource], verbs: verbs)], repository: repository)
        try bind(member, role: role, id: role, repository: repository)
      }
      let operations: [(String, String, Bool, String)] = [
        ("cluster.init", "init", true, "cluster-admin"),
        ("node.remove", "remove", true, "node-admin"),
        ("node.list", "list", false, "node-reader"),
        ("node.show", "show", false, "node-reader"),
      ]
      for (operation, subcommand, mutating, authorized) in operations {
        let routed = request(operation, body: .object([
          "commandOperation": .string(operation), "subcommand": .string(subcommand), "mutating": .bool(mutating),
        ]))
        for member in members {
          let decision = try engine.authorize(subject: subject(member), request: routed, at: evaluationDate)
          XCTAssertEqual(decision.effect, member == authorized ? .allow : .deny, "\(member) exercising \(operation)")
        }
      }
    }
  }

  func testClusterNodeMetadataRequiresExactUpdateScope() throws {
    try withSystem(subjects: ["viewer", "operator", "member"]) { repository, engine in
      let node = UUID().uuidString.lowercased()
      let neighbor = UUID().uuidString.lowercased()
      let scope = RBACScope(kind: .resource, identifier: node)
      try bind("viewer", role: "viewer", id: "metadata-viewer", repository: repository)
      try bind("operator", role: "operator", id: "metadata-operator", repository: repository)
      try createRole("node-metadata-editor", rules: [
        rule("node-update", resources: [.clusterNode], verbs: [.update], scope: scope)
      ], repository: repository)
      try bind("member", role: "node-metadata-editor", id: "metadata-editor", scope: scope, repository: repository)

      for subcommand in ["label", "taint"] {
        let operation = "node.\(subcommand)"
        let fields: [String: ControlPlaneJSONValue] = [
          "commandOperation": .string(operation), "subcommand": .string(subcommand), "mutating": .bool(true)
        ]
        let valid = request(operation, body: .object(fields))
        for id in ["viewer", "operator"] {
          XCTAssertEqual(try engine.authorize(
            subject: subject(id), request: valid, authoritativeResourceIdentifier: node, at: evaluationDate
          ).effect, .deny)
        }
        XCTAssertEqual(try engine.authorize(
          subject: subject("member"), request: valid, authoritativeResourceIdentifier: node, at: evaluationDate
        ).effect, .allow)
        XCTAssertEqual(try engine.authorize(
          subject: subject("member"), request: valid, authoritativeResourceIdentifier: neighbor, at: evaluationDate
        ).effect, .deny)
        XCTAssertEqual(try engine.authorize(
          subject: subject("member"), request: valid, at: evaluationDate
        ).effect, .deny)
        var forged = fields
        forged["mutating"] = .bool(false)
        XCTAssertThrowsError(try engine.authorize(
          subject: subject("member"), request: request(operation, body: .object(forged)),
          authoritativeResourceIdentifier: node, at: evaluationDate
        ))
      }
    }
  }

  private func withSystem(
    subjects: [String], _ body: (RBACRepository, RBACAuthorizationEngine) throws -> Void
  ) throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    try store.controlIdentities.bootstrap(identity("owner", hash: "a", declaredBy: "owner"))
    let repository = store.rbac
    try repository.bootstrapDefaultRolesAndOwner(subjectID: "owner", timestamp: createdAt)
    for (offset, subject) in subjects.enumerated() {
      let hex = String(offset + 11, radix: 16).first ?? "b"
      try store.controlIdentities.declare(identity(subject, hash: hex, declaredBy: "owner"))
    }
    try body(repository, RBACAuthorizationEngine(repository: repository))
  }

  private func identity(_ subject: String, hash: Character, declaredBy: String) -> ControlPeerIdentityRecord {
    ControlPeerIdentityRecord(
      subjectID: subject, userID: 501,
      codeIdentity: CodeIdentity(
        teamIdentifier: "993YC3JY4Q", signingIdentifier: "hostwright-\(subject)",
        codeDirectoryHash: String(repeating: String(hash), count: 40), validationMode: .installedRequirement),
      declaredBySubjectID: declaredBy, declaredAt: createdAt, updatedAt: createdAt)
  }

  private func bind(
    _ subject: String, role: String, id: String, scope: RBACScope = .init(kind: .global),
    repository: RBACRepository
  ) throws {
    _ = try repository.createBinding(
      RBACBindingRecord(
        bindingID: id, subjectID: subject, roleID: role, scope: scope, createdBySubjectID: "owner",
        createdAt: createdAt, updatedAt: createdAt))
  }

  private func createRole(_ id: String, rules: [RBACRule], repository: RBACRepository) throws {
    _ = try repository.createCustomRole(
      RBACRoleRecord(
        roleID: id, builtIn: false, rules: rules, createdBySubjectID: "owner",
        createdAt: createdAt, updatedAt: createdAt), actorSubjectID: "owner", timestamp: createdAt)
  }

  private func rule(
    _ id: String, effect: RBACEffect = .allow, resources: [RBACResource], verbs: [RBACVerb],
    scope: RBACScope = .init(kind: .global), conditions: [RBACCondition] = []
  ) -> RBACRule {
    RBACRule(
      identifier: id, effect: effect, resources: resources, verbs: verbs, scope: scope,
      conditions: conditions)
  }

  private func request(
    _ operation: String, body: ControlPlaneJSONValue? = nil
  ) -> ControlRequestEnvelope {
    ControlRequestEnvelope(
      requestID: "request-\(operation)-\(UUID().uuidString)", operation: operation,
      timeoutMilliseconds: 1_000, body: body)
  }

  private func body(
    project: String? = nil, resource: String? = nil, profile: String? = nil,
    subcommand: String? = nil, mutating: Bool? = nil
  ) -> ControlPlaneJSONValue {
    var fields: [String: ControlPlaneJSONValue] = [:]
    if let project { fields["projectUUID"] = .string(project) }
    if let resource { fields["resourceUUID"] = .string(resource) }
    if let profile { fields["profileHash"] = .string(profile) }
    if let subcommand { fields["subcommand"] = .string(subcommand) }
    if let mutating { fields["mutating"] = .bool(mutating) }
    return .object(fields)
  }

  private func subject(_ id: String) -> LocalSubject {
    let hashes: [String: Character] = [
      "owner": "a", "viewer": "b", "operator": "c", "maintainer": "d", "security": "e",
      "unbound": "b", "member": "b", "scoped": "b", "delegate": "b", "expired-delegate": "c",
      "project-member": "c",
      "streamer": "d",
    ]
    return LocalSubject(
      identifier: id, userID: 501,
      codeIdentityHash: String(repeating: String(hashes[id] ?? "b"), count: 40))
  }

  private func XCTAssertAllowed(
    _ engine: RBACAuthorizationEngine, subject: String, request: ControlRequestEnvelope,
    rules: [String], file: StaticString = #filePath, line: UInt = #line
  ) {
    do {
      let decision = try engine.authorize(subject: self.subject(subject), request: request, at: evaluationDate)
      XCTAssertEqual(decision.effect, .allow, file: file, line: line)
      XCTAssertEqual(decision.reasonCode, "authorization.allowed", file: file, line: line)
      XCTAssertEqual(decision.ruleIdentifiers, rules, file: file, line: line)
    } catch {
      XCTFail("authorization unexpectedly threw: \(error)", file: file, line: line)
    }
  }

  private func XCTAssertDenied(
    _ engine: RBACAuthorizationEngine, subject: String, request: ControlRequestEnvelope,
    reason: String, rules: [String] = [], file: StaticString = #filePath, line: UInt = #line
  ) {
    do {
      let decision = try engine.authorize(subject: self.subject(subject), request: request, at: evaluationDate)
      XCTAssertEqual(decision.effect, .deny, file: file, line: line)
      XCTAssertEqual(decision.reasonCode, reason, file: file, line: line)
      XCTAssertEqual(decision.ruleIdentifiers, rules, file: file, line: line)
    } catch {
      XCTFail("authorization unexpectedly threw: \(error)", file: file, line: line)
    }
  }

  private func temporaryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "hostwright-rbac-engine-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return root
  }
}
