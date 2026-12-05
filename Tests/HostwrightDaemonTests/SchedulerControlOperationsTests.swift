import Foundation
import HostwrightManifest
import HostwrightReconciler
import XCTest

@testable import HostwrightControlPlane
@testable import HostwrightDaemon
@testable import HostwrightScheduler
@testable import HostwrightState

final class SchedulerControlOperationsTests: XCTestCase {
  func testReleaseAdmitsAndExplainsSoftPlacementPreferences() throws {
    let capacity = try ResourceVector(["cpu": 4])
    func node(_ name: String) throws -> SchedulerNode {
      let labels = ["hostwright.io/node": name]
      return try SchedulerNode(snapshot: NodePlacementSnapshot(
        nodeID: UUID(), capacity: capacity, allocation: .zero, architecture: "arm64",
        runtime: "linux-vm", provider: "apple-container-cli", labels: labels
      ), topologyDomains: labels)
    }
    let control = try node("control")
    let worker = try node("worker")
    let group = "demo/web"
    let key = "hostwright.io/node"
    let preference = try SchedulerTopologyPreference(
      groupID: group, spreadKey: key,
      preferredAffinity: [SchedulerWeightedLabelSelectorPreference(
        weight: 10, selector: SchedulerLabelSelector(key: key, operator: .equals, values: ["worker"])
      )], preferredAntiAffinity: [SchedulerWeightedLabelSelectorPreference(
        weight: 10, selector: SchedulerLabelSelector(key: key, operator: .equals, values: ["control"])
      )]
    )
    func input(_ policy: SchedulerTopologyUnsatisfiablePolicy) throws -> SchedulerEngineInput {
      try SchedulerEngineInput(pendingWorkloads: [SchedulerWorkload(
        requirements: WorkloadPlacementRequirements(workloadID: UUID(), request: ResourceVector(["cpu": 1]),
          affinity: NodeAffinity(topologySpreads: [SchedulerHardTopologySpread(
            topologyKey: key, maxSkew: 1, whenUnsatisfiable: policy, groupID: group
          )])),
        priority: 0, subjectID: "owner", projectID: "demo", topology: preference
      )], nodes: [control, worker])
    }
    let soft = try input(.scheduleAnyway)
    XCTAssertTrue(LocalLifecycleScheduler.supports(soft))
    XCTAssertFalse(try LocalLifecycleScheduler.supports(input(.doNotSchedule)))
    let decision = try XCTUnwrap(SchedulerEngine().plan(soft).workloadDecisions.first)
    XCTAssertEqual(decision.chosenNodeID, worker.nodeID)
    XCTAssertTrue(decision.explanation.detailKeys.contains { $0.hasPrefix("score:schedule-anyway:hostwright.io/node:") })
    let alternative = try XCTUnwrap(decision.feasibleAlternatives.first { $0.nodeID == control.nodeID })
    XCTAssertTrue(alternative.topologyDetails?.contains("score:preferred-anti-affinity:penalty=3500") == true)
  }

  func testReleaseAdmitsHardOnlySpreadMappedFromAManifest() throws {
    let source = """
      version: 3
      project: demo
      services:
        web:
          image: ghcr.io/example/web:latest
          resources:
            requests: {cpus: 1, memory: 256MiB}
            limits: {cpus: 1, memory: 256MiB}
          scheduling:
            topologySpread:
              - {topologyKey: zone, maxSkew: 1, whenUnsatisfiable: do-not-schedule}
      """
    let manifest = try ManifestValidator.validated(source)
    let workload = try XCTUnwrap(ManifestSchedulerAdmissionBridge.admit(manifest: manifest, subjectID: "owner").first).workload
    XCTAssertEqual(workload.topology.groupID, "demo/web")
    XCTAssertNil(workload.topology.spreadKey)
    let node = try SchedulerNode(snapshot: NodePlacementSnapshot(
      nodeID: UUID(), capacity: ResourceVector(["cpu": 4, "memory": 4_294_967_296]), allocation: .zero,
      architecture: "arm64", runtime: "linux-vm", provider: "apple-container-cli", labels: ["zone": "east"]
    ), topologyDomains: ["zone": "east"])
    let input = try SchedulerEngineInput(pendingWorkloads: [workload], nodes: [node])
    XCTAssertTrue(LocalLifecycleScheduler.supports(input))
    let decision = try XCTUnwrap(SchedulerEngine().plan(input).workloadDecisions.first)
    XCTAssertEqual(decision.chosenNodeID, node.nodeID)
    XCTAssertFalse(decision.explanation.detailKeys.contains { $0.hasPrefix("score:schedule-anyway:") })

    let mixedManifest = try ManifestValidator.validated(
      source + "\n        - {topologyKey: zone-secondary, maxSkew: 1, whenUnsatisfiable: schedule-anyway}"
    )
    let mixedWorkload = try XCTUnwrap(ManifestSchedulerAdmissionBridge.admit(manifest: mixedManifest, subjectID: "owner").first).workload
    XCTAssertEqual(mixedWorkload.topology.spreadKey, "zone-secondary")
    XCTAssertTrue(try LocalLifecycleScheduler.supports(SchedulerEngineInput(pendingWorkloads: [mixedWorkload], nodes: [node])))
  }

  func testReleaseKeepsHardFilteringWhenTheFirstSpreadKeyIsHardAndAnotherIsSoft() throws {
    let capacity = try ResourceVector(["cpu": 4])
    let charge = try ResourceVector(["cpu": 1])
    func node(zone: String, rack: String, allocation: ResourceVector) throws -> SchedulerNode {
      let labels = ["zone": zone, "rack": rack]
      return try SchedulerNode(snapshot: NodePlacementSnapshot(
        nodeID: UUID(), capacity: capacity, allocation: allocation, architecture: "arm64",
        runtime: "linux-vm", provider: "apple-container-cli", labels: labels
      ), topologyDomains: labels)
    }
    let east = try node(zone: "east", rack: "a", allocation: charge)
    let west = try node(zone: "west", rack: "b", allocation: .zero)
    let group = "demo/web"
    let hard = try SchedulerHardTopologySpread(topologyKey: "zone", maxSkew: 1, whenUnsatisfiable: .doNotSchedule, groupID: group)
    let soft = try SchedulerHardTopologySpread(topologyKey: "rack", maxSkew: 1, whenUnsatisfiable: .scheduleAnyway, groupID: group)
    let existingID = UUID()
    let pendingID = UUID()
    let existing = try SchedulerWorkload(
      requirements: WorkloadPlacementRequirements(workloadID: existingID, request: charge),
      priority: 2, subjectID: "owner", projectID: "demo", topology: SchedulerTopologyPreference(groupID: group)
    )
    let placement = try SchedulerExistingPlacement(workloadID: existingID, nodeID: east.nodeID, allocation: charge, topologyGroupID: group)
    func input(spreadKey: String) throws -> SchedulerEngineInput {
      let pending = try SchedulerWorkload(
        requirements: WorkloadPlacementRequirements(workloadID: pendingID, request: charge, affinity: NodeAffinity(topologySpreads: [hard, soft])),
        priority: 1, subjectID: "owner", projectID: "demo", topology: SchedulerTopologyPreference(groupID: group, spreadKey: spreadKey)
      )
      return try SchedulerEngineInput(pendingWorkloads: [pending, existing], nodes: [east, west], existingPlacements: [placement])
    }
    XCTAssertFalse(try LocalLifecycleScheduler.supports(input(spreadKey: "zone")))
    let input = try input(spreadKey: "rack")
    XCTAssertTrue(LocalLifecycleScheduler.supports(input))
    let decision = try XCTUnwrap(SchedulerEngine().plan(input).workloadDecisions.first { $0.workloadID == pendingID })
    XCTAssertEqual(decision.chosenNodeID, west.nodeID)
    XCTAssertTrue(decision.filterFailures.contains { $0.nodeID == east.nodeID })
    XCTAssertTrue(decision.explanation.detailKeys.contains {
      $0.hasPrefix("score:schedule-anyway:rack:") && $0.contains("projected-skew=0")
    })
  }

  func testReleaseAdmitsMultipleNodesAndRejectsPreemptionBeforePersistence() throws {
    let node = try SchedulerNode(snapshot: NodePlacementSnapshot(
      nodeID: UUID(), capacity: ResourceVector(["cpu": 4, "memory": 4_294_967_296]), allocation: .zero,
      architecture: "arm64", runtime: "linux-vm", provider: "apple-container-cli"
    ))
    let second = try SchedulerNode(snapshot: NodePlacementSnapshot(
      nodeID: UUID(), capacity: node.capacity, allocation: .zero,
      architecture: "arm64", runtime: "linux-vm", provider: "apple-container-cli"
    ))
    let supported = try SchedulerEngineInput(pendingWorkloads: [], nodes: [node, second])
    XCTAssertTrue(LocalLifecycleScheduler.supports(supported))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    XCTAssertNil(try LocalLifecycleScheduler.rejection(
      request: schedulerRequest(operation: "scheduler.plan", input: supported), repository: store.schedulerAdmissions
    ))
    let preempting = try SchedulerWorkload(
      requirements: WorkloadPlacementRequirements(workloadID: UUID(), request: ResourceVector(["cpu": 1])),
      priority: 1, subjectID: "owner", projectID: "project-a", preemptionEligibility: .eligible
    )
    let deferred = try SchedulerEngineInput(pendingWorkloads: [preempting], nodes: [node, second])
    let rejected = try XCTUnwrap(LocalLifecycleScheduler.rejection(
      request: schedulerRequest(operation: "scheduler.plan", input: deferred), repository: store.schedulerAdmissions
    ))
    XCTAssertEqual(rejected.error?.code, "schedulerUnsupportedReleaseScope")
    XCTAssertEqual(rejected.reasonCode, .invalidRequest)
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
  }

  func testPlanAndSimulationArePureAndReplayable() throws {
    let input = try SchedulerEngineInput(pendingWorkloads: [], nodes: [])
    let storeRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("hostwright-scheduler-read-(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: storeRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: storeRoot) }
    let store = SQLiteStateStore(path: storeRoot.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let nodeID = UUID(uuidString: "00000000-0000-0000-0000-000000000010")!
    XCTAssertNil(try store.schedulerAdmissions.nodeCapacity(nodeID: nodeID))

    let plan = try XCTUnwrap(
      SchedulerControlOperations.handle(
        request: try schedulerRequest(operation: "scheduler.plan", input: input)))
    let simulation = try XCTUnwrap(
      SchedulerControlOperations.handle(
        request: try schedulerRequest(operation: "scheduler.simulate", input: input)))

    XCTAssertEqual(plan.status, .rejected)
    XCTAssertEqual(plan.reasonCode, .internalError)
    XCTAssertEqual(plan.error?.code, "schedulerAuthorityUnavailable")
    XCTAssertEqual(plan.protocolRevision, .current)
    XCTAssertEqual(simulation.status, .completed)
    XCTAssertEqual(simulation.protocolRevision, .current)
    let simulationDecision = try decodeDecision(from: simulation)
    XCTAssertEqual(simulationDecision.inputDigest, input.inputDigest)
    XCTAssertFalse(SchedulerControlOperations.isReadOnly(operation: "scheduler.plan"))
    XCTAssertTrue(SchedulerControlOperations.isReadOnly(operation: "scheduler.simulate"))
    XCTAssertFalse(SchedulerControlOperations.mutatingOperations.isEmpty)
    XCTAssertTrue(SchedulerControlOperations.mutatingOperations.contains("scheduler.plan"))
    XCTAssertTrue(SchedulerControlOperations.mutatingOperations.contains("scheduler.apply"))
    XCTAssertTrue(SchedulerControlOperations.mutatingOperations.contains("scheduler.release"))

    // The read path has no state repository or runtime dependency. The
    // sentinel state remains empty before and after both pure operations.
    XCTAssertNil(try store.schedulerAdmissions.nodeCapacity(nodeID: nodeID))
    XCTAssertEqual(try store.schedulerAdmissions.reservations(nodeID: nodeID), [])
  }

  func testProjectScopeRejectsCrossProjectEntitiesAndBudgets() throws {
    let node = try makeNode()
    let crossProjectWorkload = try SchedulerWorkload(
      requirements: try WorkloadPlacementRequirements(
        workloadID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        request: try ResourceVector(["cpu": 1])
      ),
      priority: 1,
      subjectID: "subject",
      projectID: "project-b"
    )
    let crossProjectInput = try SchedulerEngineInput(
      pendingWorkloads: [crossProjectWorkload], nodes: [node])
    let crossProjectResponse = try XCTUnwrap(
      SchedulerControlOperations.handle(
        request: try schedulerRequest(operation: "scheduler.simulate", input: crossProjectInput)))
    assertSafeScopeRejection(crossProjectResponse)

    let crossProjectFairness = try SchedulerFairnessState(
      subjectID: "subject", projectID: "project-b")
    let fairnessInput = try SchedulerEngineInput(
      pendingWorkloads: [], nodes: [node], fairnessStates: [crossProjectFairness])
    let fairnessResponse = try XCTUnwrap(
      SchedulerControlOperations.handle(
        request: try schedulerRequest(operation: "scheduler.simulate", input: fairnessInput)))
    assertSafeScopeRejection(fairnessResponse)

    let budget = try SchedulerDisruptionBudget(
      budgetID: "budget-a", projectID: "project-b", remainingVictimCount: 1,
      remainingDisruptionCostBasisPoints: 100)
    let budgetInput = try SchedulerEngineInput(
      pendingWorkloads: [], nodes: [node], disruptionBudgets: [budget])
    let budgetResponse = try XCTUnwrap(
      SchedulerControlOperations.handle(
        request: try schedulerRequest(operation: "scheduler.simulate", input: budgetInput)))
    assertSafeScopeRejection(budgetResponse)

    let inputValue = try encodedValue(crossProjectInput)
    let missingProject = ControlRequestEnvelope(
      protocolRevision: .current,
      requestID: "scheduler-missing-project",
      operation: "scheduler.simulate",
      timeoutMilliseconds: 1_000,
      body: .object(["input": inputValue])
    )
    let missingProjectResponse = try XCTUnwrap(
      SchedulerControlOperations.handle(request: missingProject))
    assertSafeScopeRejection(missingProjectResponse)
  }

  func testReleasePersistsIntentRequiresAbsenceEvidenceAndReplays() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "hostwright-scheduler-release-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SQLiteStateStore(path: root.appendingPathComponent("state.sqlite").path)
    try store.migrate()
    let projectUUID = "00000000-0000-0000-0000-0000000000a1"
    let createdAt = "2026-08-31T12:00:00Z"
    try store.controlIdentities.bootstrap(
      ControlPeerIdentityRecord(
        subjectID: "subject",
        userID: 501,
        codeIdentity: CodeIdentity(
          teamIdentifier: "993YC3JY4Q",
          signingIdentifier: "hostwright-scheduler-release-tests",
          codeDirectoryHash: String(repeating: "a", count: 40),
          validationMode: .installedRequirement
        ),
        declaredBySubjectID: "subject",
        declaredAt: createdAt,
        updatedAt: createdAt
      )
    )
    try store.withValidatedConnection { connection in
      try connection.run(
        """
        INSERT INTO projects (
          id, name, manifest_path, manifest_hash, created_at, updated_at,
          resource_uuid, manifest_version, mutation_provider, provider_generation
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        bindings: [
          .text("project-a"), .text("project-a"), .null,
          .text(String(repeating: "a", count: 64)), .text(createdAt),
          .text(createdAt), .text(projectUUID), .int(1), .null, .int(0),
        ]
      )
    }
    let repository = store.schedulerAdmissions
    let nodeID = UUID(uuidString: "00000000-0000-0000-0000-000000000010")!
    let workloadID = UUID(uuidString: "00000000-0000-0000-0000-000000000011")!
    let decisionID = UUID(uuidString: "00000000-0000-0000-0000-000000000012")!
    let inputDigest = String(repeating: "1", count: 64)
    let capacity = try SchedulerNodeCapacitySnapshot(
      nodeID: nodeID,
      capacity: try ResourceVector(["cpu": 2]),
      generation: 1,
      observedAt: createdAt
    )
    _ = try repository.recordNodeCapacity(snapshot: capacity)
    let decision = try SchedulerDecision(
      decisionID: decisionID,
      inputDigest: inputDigest,
      orderedWorkloadIDs: [workloadID],
      workloadDecisions: [
        try SchedulerWorkloadDecision(
          workloadID: workloadID,
          outcome: .placed,
          chosenNodeID: nodeID,
          scoreComponents: .zero,
          feasibleAlternatives: [],
          filterFailures: [],
          preemption: nil,
          explanation: try SchedulerDecisionExplanation(
            code: .placed,
            summary: "release qualification placement"
          )
        ),
      ]
    )
    let artifactBinding = try SchedulerDecisionWorkloadBinding(
      workloadID: workloadID,
      nodeID: nodeID,
      resources: try ResourceVector(["cpu": 1]),
      capacityDigest: capacity.capacityDigest,
      capacityGeneration: capacity.generation,
      ownerSubjectID: "subject",
      projectUUID: projectUUID
    )
    _ = try repository.recordDecisionArtifact(
      decision: decision,
      workloadBindings: [artifactBinding],
      projectUUID: projectUUID,
      configDigest: String(repeating: "2", count: 64),
      profileDigest: String(repeating: "3", count: 64),
      lifecyclePlanDigest: String(repeating: "4", count: 64),
      createdAt: createdAt,
      updatedAt: createdAt
    )
    let reservation = try repository.reserve(
      binding: try SchedulerAdmissionBinding(
        decisionID: decisionID,
        workloadID: workloadID,
        nodeID: nodeID,
        resources: artifactBinding.resources,
        nodeCapacityDigest: capacity.capacityDigest,
        nodeCapacityGeneration: capacity.generation,
        inputDigest: inputDigest,
        configDigest: String(repeating: "2", count: 64),
        profileDigest: String(repeating: "3", count: 64),
        lifecyclePlanDigest: String(repeating: "4", count: 64),
        ownerSubjectID: "subject",
        projectUUID: projectUUID,
        createdAt: createdAt,
        expiresAt: "2026-08-31T12:05:00Z"
      ),
      authority: try SchedulerAdmissionAuthority(
        nodeCapacityDigest: capacity.capacityDigest,
        nodeCapacityGeneration: capacity.generation,
        inputDigest: inputDigest,
        configDigest: String(repeating: "2", count: 64),
        profileDigest: String(repeating: "3", count: 64),
        lifecyclePlanDigest: String(repeating: "4", count: 64),
        expectedNodeEpoch: 1
      )
    )
    _ = try repository.commit(
      reservationID: reservation.reservationID,
      expectedToken: reservation.fencingToken,
      updatedAt: "2026-08-31T12:01:00Z"
    )
    let request = ControlRequestEnvelope(
      protocolRevision: .current,
      requestID: "scheduler-release-request",
      operation: SchedulerControlOperation.release.rawValue,
      timeoutMilliseconds: 1_000,
      body: .object([
        "projectID": .string("project-a"),
        "decisionID": .string(decisionID.uuidString.lowercased()),
        "workloadID": .string(workloadID.uuidString.lowercased()),
        "expectedInputDigest": .string(inputDigest),
      ])
    )
    let unauthorized = try XCTUnwrap(SchedulerControlOperations.handle(
      request: request,
      repository: repository,
      subjectID: "other-subject",
      now: { "2026-08-31T12:01:30Z" },
      runtimeRelease: { _ in
        XCTFail("An unauthorized release reached the runtime boundary.")
        return SchedulerControlOperations.ReleaseExecutionResult(
          mutation: .null,
          evidenceDigest: String(repeating: "6", count: 64),
          verifiedAt: "2026-08-31T12:01:31Z"
        )
      }
    ))
    XCTAssertEqual(unauthorized.status, .rejected)
    XCTAssertEqual(unauthorized.reasonCode, .invalidRequest)
    XCTAssertEqual(unauthorized.error?.code, "schedulerDecisionStale")
    XCTAssertEqual(
      try repository.reservation(id: reservation.reservationID)?.status,
      .committed
    )

    let failed = try XCTUnwrap(SchedulerControlOperations.handle(
      request: request,
      repository: repository,
      subjectID: "subject",
      now: { "2026-08-31T12:02:00Z" },
      runtimeRelease: { _ in
        throw SchedulerControlOperationError.runtimeMutationFailed
      }
    ))
    XCTAssertEqual(failed.status, .rejected)
    XCTAssertEqual(failed.reasonCode, .internalError)
    XCTAssertEqual(failed.error?.code, "schedulerRuntimeMutationFailed")
    XCTAssertEqual(
      try repository.reservation(id: reservation.reservationID)?.status,
      .releasePending
    )
    XCTAssertEqual(try repository.availableCapacity(nodeID: nodeID).values, ["cpu": 1])

    let completed = try XCTUnwrap(SchedulerControlOperations.handle(
      request: request,
      repository: repository,
      subjectID: "subject",
      now: { "2026-08-31T12:03:00Z" },
      runtimeRelease: { releasing in
        guard releasing.status == .releasePending else {
          throw SchedulerAdmissionError.invalidBinding(field: "release-status")
        }
        return SchedulerControlOperations.ReleaseExecutionResult(
          mutation: .object(["status": .string("absent")]),
          evidenceDigest: String(repeating: "5", count: 64),
          verifiedAt: "2026-08-31T12:04:00Z"
        )
      }
    ))
    XCTAssertEqual(completed.status, .completed)
    XCTAssertEqual(
      try repository.reservation(id: reservation.reservationID)?.status,
      .released
    )
    XCTAssertEqual(try repository.availableCapacity(nodeID: nodeID).values, ["cpu": 2])

    let replay = try XCTUnwrap(SchedulerControlOperations.handle(
      request: request,
      repository: repository,
      subjectID: "subject",
      now: { "2026-08-31T12:05:00Z" },
      runtimeRelease: { _ in
        throw SchedulerControlOperationError.runtimeMutationFailed
      }
    ))
    XCTAssertEqual(replay.status, .completed)
    XCTAssertEqual(
      try repository.reservation(id: reservation.reservationID)?.status,
      .released
    )
  }

  private func schedulerRequest(
    operation: String,
    input: SchedulerEngineInput,
    projectID: String = "project-a"
  ) throws -> ControlRequestEnvelope {
    ControlRequestEnvelope(
      protocolRevision: .current,
      requestID: "(operation)-request",
      operation: operation,
      timeoutMilliseconds: 1_000,
      body: .object([
        "projectID": .string(projectID),
        "input": try encodedValue(input),
      ])
    )
  }

  private func encodedValue<T: Encodable>(_ value: T) throws -> ControlPlaneJSONValue {
    try JSONDecoder().decode(
      ControlPlaneJSONValue.self,
      from: try ControlPlaneCanonicalJSON.encode(value)
    )
  }

  private func decodeDecision(from response: ControlResponseEnvelope) throws -> SchedulerDecision {
    try JSONDecoder().decode(
      SchedulerDecision.self,
      from: try ControlPlaneCanonicalJSON.encode(try XCTUnwrap(response.result))
    )
  }

  private func assertSafeScopeRejection(
    _ response: ControlResponseEnvelope,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertEqual(response.status, .rejected, file: file, line: line)
    XCTAssertEqual(response.reasonCode, .invalidRequest, file: file, line: line)
    XCTAssertEqual(response.error?.code, "schedulerInvalidRequest", file: file, line: line)
    XCTAssertFalse(response.error?.message.contains("project-b") == true, file: file, line: line)
  }

  private func makeNode() throws -> SchedulerNode {
    try SchedulerNode(
      snapshot: try NodePlacementSnapshot(
        nodeID: UUID(uuidString: "00000000-0000-0000-0000-000000000010")!,
        capacity: try ResourceVector(["cpu": 2]),
        allocation: .zero,
        architecture: "arm64",
        runtime: "linux-vm",
        provider: "provider"
      )
    )
  }
}
