import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
import HostwrightRuntime
import HostwrightScheduler
@testable import HostwrightState
import XCTest

final class ClusterTeardownJournalTests: XCTestCase {
    func testScaleDownPromotesOnlyAfterExactReceiptsAndKeepsDepartedGeneration() throws {
        try checkScaleDownReceipts(controlDeparts: false)
    }

    func testScaleDownRequiresVerifiedControllerSagaBeforePromoting() throws {
        try checkScaleDownReceipts(controlDeparts: true)
    }

    func testScaleDownRetainedControllerResolvesOriginalVerifiedOwnership() throws {
        try checkScaleDownReceipts(controlDeparts: false, controlStays: true)
    }

    private func checkScaleDownReceipts(controlDeparts: Bool, controlStays: Bool = false) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-scale-down-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("control.sqlite").path
        let store = SQLiteStateStore(path: database)
        try store.migrate()
        let authority = try controlAuthority(store)
        let subject = "scale-down-operator"
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-scale-down-fixture",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: code,
            declaredBySubjectID: subject, declaredAt: timestamp, updatedAt: timestamp))
        let project = UUID(), operation = UUID()
        let kept = controlStays ? authority.controlNodeUUID : UUID()
        let departed = controlDeparts ? authority.controlNodeUUID : UUID()
        let keptLeaf = String(repeating: "a", count: 64), departedLeaf = String(repeating: "b", count: 64)
        if !controlStays { try installWorker(kept, leaf: keptLeaf, store: store) }
        if !controlDeparts { try installWorker(departed, leaf: departedLeaf, store: store) }
        let first: [String: Any] = ["nodeUUID": kept.uuidString, "serviceName": "api", "epoch": 1, "replicaIndex": 0]
        let second: [String: Any] = ["nodeUUID": departed.uuidString, "serviceName": "api", "epoch": 4, "replicaIndex": 1]
        func input(_ rows: [[String: Any]], manifest: String) throws -> ClusterAssignmentRecoveryInputs {
            let bytes = try JSONSerialization.data(withJSONObject: ["projectUUID": project.uuidString, "replicas": rows], options: .sortedKeys)
            return try .init(canonicalManifest: manifest, canonicalPlacementMapJSON: String(decoding: bytes, as: UTF8.self))
        }
        let before = try input([first, second], manifest: "project: scale-down-before")
        let after = try input([first], manifest: "project: scale-down-after")
        let path = root.appendingPathComponent("hostwright.yaml").path
        let options = ClusterInitialUpJournal.Options(authority: authority, subject: subject, timeoutSeconds: 30,
            parallelism: 1, controlManifestPath: controlStays ? path : nil, sourceManifestPath: path)
        let previousOptions = ClusterInitialUpJournal.Options(authority: authority, subject: subject, timeoutSeconds: 30,
            parallelism: 1, controlManifestPath: (controlDeparts || controlStays) ? path : nil, sourceManifestPath: path)
        try installCompletedUp(project: project, nodes: [kept, departed], inputs: before, options: previousOptions, store: store)
        let journal = ClusterInitialUpJournal(store: store)
        let previous = try XCTUnwrap(journal.load(project: project))
        let projectID = "project-scale-down"
        func saga(_ command: String, binding: ClusterAssignmentBinding, operation: UUID, verified: Bool) -> OperationGroupRecord {
            OperationGroupRecord(id: UUID().uuidString.lowercased(), operationID: operation.uuidString.lowercased(),
                groupKind: "lifecycle-v1", projectID: projectID, serviceName: nil, plannedActionType: command,
                status: verified ? .succeeded : .interrupted, groupIdempotencyKey: binding.nodePlanSHA256, planHash: binding.nodePlanSHA256,
                checkpoint: verified ? "verified" : "intent-persisted", lockOwner: nil, lockExpiresAt: nil, rollbackAvailable: false,
                manualRecoveryHintRedacted: "", createdAt: timestamp, updatedAt: timestamp, metadataJSONRedacted: "{}",
                fencingToken: binding.fencingToken.uuidString.lowercased(), intentJSONRedacted: "{}")
        }
        if controlDeparts || controlStays {
            try store.desiredStates.registerProjectForAdmission(StateProjectRecord(id: projectID, name: "scale-down",
                manifestPath: path, manifestHash: before.manifestSHA256, createdAt: timestamp, updatedAt: timestamp,
                resourceUUID: project.uuidString.lowercased(), manifestVersion: HostwrightContractVersions.manifest,
                mutationProvider: RuntimeProviderID.appleContainerCLI.rawValue, providerGeneration: 1))
            let baseline = try XCTUnwrap(previous.assignments[authority.controlNodeUUID])
            try store.withValidatedConnection {
                try store.operationGroups.insert(saga("up", binding: baseline, operation: previous.operationUUID, verified: true), on: $0)
            }
        }
        let plan = String(repeating: "f", count: 64)
        let successors = try previous.assignments.mapValues { _ in
            try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 2, fencingToken: UUID(), inputs: after)
                .confirmed(nodePlanSHA256: plan)
        }
        func reserve(_ journal: ClusterInitialUpJournal, operation: UUID, digest: String) throws -> ClusterInitialUpJournal.ScaleDown {
            try journal.reserveScaleDown(operation: operation, previous: previous, planSHA256: digest, inputs: after,
                                         options: options, assignments: successors, authority: authority, operatorGeneration: 1)
        }
        let pending = try reserve(journal, operation: operation, digest: plan)
        XCTAssertFalse(pending.completed)
        XCTAssertEqual(try journal.load(project: project), previous)
        XCTAssertTrue(try journal.hasUnsettledDisruptions(project: project))
        XCTAssertEqual(try journal.placementUsage(on: [kept, departed], authority: authority).map(\.inputs), [before])
        XCTAssertThrowsError(try reserve(journal, operation: UUID(), digest: String(repeating: "d", count: 64)))

        let reopened = ClusterInitialUpJournal(store: SQLiteStateStore(path: database))
        XCTAssertEqual(try reopened.loadScaleDown(project: project, confirmation: plan, authority: authority), pending)
        XCTAssertEqual(try reserve(reopened, operation: operation, digest: plan), pending)
        func record(_ node: UUID, leaf: String?, operation: UUID) throws -> ClusterInitialUpJournal.ScaleDown {
            try reopened.recordScaleDownReceipt(project: project, confirmation: plan, operation: operation, node: node,
                binding: XCTUnwrap(successors[node]), leaf: leaf, authority: authority)
        }
        let firstNode = controlStays ? departed : kept
        let firstLeaf = controlStays ? departedLeaf : keptLeaf
        let lastNode = controlStays ? kept : departed
        XCTAssertThrowsError(try record(firstNode, leaf: controlStays ? keptLeaf : departedLeaf, operation: operation))
        XCTAssertThrowsError(try record(firstNode, leaf: firstLeaf, operation: UUID()))
        let partial = try record(firstNode, leaf: firstLeaf, operation: operation)
        XCTAssertFalse(partial.completed)
        XCTAssertEqual(try record(firstNode, leaf: firstLeaf, operation: operation), partial)
        XCTAssertEqual(try reopened.load(project: project), previous)
        if controlDeparts || controlStays {
            let binding = try XCTUnwrap(successors[lastNode])
            let predecessor = try XCTUnwrap(previous.assignments[lastNode])
            let intent = saga("stop", binding: binding, operation: operation, verified: false)
            func stage(predecessor: ClusterAssignmentBinding, manifestPath: String) throws {
                try reopened.stageControlScaleDownIntent(intent, binding: binding, operation: operation, confirmation: plan,
                    predecessor: predecessor, manifestPath: manifestPath, authority: authority)
            }
            XCTAssertThrowsError(try record(lastNode, leaf: nil, operation: operation))
            XCTAssertThrowsError(try stage(predecessor: binding, manifestPath: path))
            XCTAssertThrowsError(try stage(predecessor: predecessor, manifestPath: path + ".other"))
            try stage(predecessor: predecessor, manifestPath: path)
            try stage(predecessor: predecessor, manifestPath: path)
            XCTAssertThrowsError(try record(lastNode, leaf: nil, operation: operation))
            _ = try store.operationGroups.resumeInterrupted(groupID: intent.id, expectedFencingToken: intent.fencingToken,
                lockOwner: "scale-down-test", lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)),
                updatedAt: timestamp)
            XCTAssertThrowsError(try record(lastNode, leaf: nil, operation: operation))
            XCTAssertEqual(try reopened.load(project: project), previous)
            try store.operationGroups.finish(groupID: intent.id, status: .succeeded, checkpoint: "verified",
                manualRecoveryHintRedacted: "", updatedAt: timestamp, metadataJSONRedacted: "{}")
            func storeSagaFence(_ fence: UUID) throws {
                try store.withValidatedConnection {
                    try $0.run("UPDATE operation_groups SET fencing_token = ? WHERE id = ?",
                        bindings: [.text(fence.uuidString.lowercased()), .text(intent.id)])
                }
            }
            try storeSagaFence(UUID())
            XCTAssertThrowsError(try record(lastNode, leaf: nil, operation: operation))
            try storeSagaFence(binding.fencingToken)
        }
        let leaf = (controlDeparts || controlStays) ? nil : departedLeaf
        let completed = try record(lastNode, leaf: leaf, operation: operation)
        XCTAssertTrue(completed.completed)
        XCTAssertEqual(try record(lastNode, leaf: leaf, operation: operation), completed)
        let current = try XCTUnwrap(reopened.load(project: project))
        XCTAssertEqual(current.operationUUID, operation)
        XCTAssertEqual(Set(current.assignments.keys), [kept])
        XCTAssertEqual(try reopened.nextAssignmentGeneration(project: project, node: departed, authority: authority), 3)
        XCTAssertEqual(try reopened.placementUsage(on: [kept, departed], authority: authority).map(\.nodes), [[kept]])
        XCTAssertFalse(try reopened.hasUnsettledDisruptions(project: project))
        if controlStays {
            let binding = try XCTUnwrap(current.assignments[kept])
            let predecessor = try XCTUnwrap(previous.assignments[kept])
            let ownership = try reopened.verifiedControlScaleDownOwnershipSource(binding: binding, operation: operation, authority: authority)
            XCTAssertEqual(ownership.binding, predecessor)
            XCTAssertEqual(ownership.inputs, before)
            XCTAssertEqual(ownership.clusterOperationUUID, previous.operationUUID)
            XCTAssertThrowsError(try reopened.verifiedControlScaleDownOwnershipSource(
                binding: predecessor, operation: previous.operationUUID, authority: authority))
            try store.withValidatedConnection {
                try $0.run("UPDATE operation_groups SET checkpoint = 'intent-persisted' WHERE operation_id = ?",
                    bindings: [.text(operation.uuidString.lowercased())])
            }
            XCTAssertThrowsError(try reopened.verifiedControlScaleDownOwnershipSource(
                binding: binding, operation: operation, authority: authority))
        }
    }

    func testControlRunKeepsExactApprovalAndReceiptAcrossReopens() throws {
        try checkControlRunReceipt(revoked: false)
    }

    func testControllerReleasesRemovedWorkerRunOnlyWithTheExactAuthenticatedProof() throws {
        try checkControlRunReceipt(revoked: true)
    }

    private func checkControlRunReceipt(revoked: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-control-run-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now)
        let subject = "operator"
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-run-journal",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: code,
            declaredBySubjectID: subject, declaredAt: timestamp, updatedAt: timestamp))
        let authority = try controlAuthority(store)
        let project = UUID()
        let node = UUID()
        let leaf = String(repeating: "a", count: 64)
        try installWorker(node, leaf: leaf, store: store)
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: """
            version: 3
            project: demo
            services:
              api:
                image: local/demo:latest
                resources:
                  requests: {cpus: 1, memory: 256MiB}
                  limits: {cpus: 1, memory: 256MiB}
            """,
            canonicalPlacementMapJSON: "{\"projectUUID\":\"\(project.uuidString)\",\"replicas\":[{\"epoch\":1,\"nodeUUID\":\"\(node.uuidString)\",\"replicaIndex\":0,\"serviceName\":\"api\"}]}")
        let options = ClusterInitialUpJournal.Options(authority: authority, subject: subject, timeoutSeconds: 20, parallelism: 1)
        try installCompletedUp(project: project, nodes: [node], inputs: inputs, options: options, store: store)
        let current = try XCTUnwrap(ClusterInitialUpJournal(store: store).projectStatus(project: project, authority: authority))
        let assignment = try XCTUnwrap(current.nodes[node]).binding
        let lifecycle = ClusterInitialUpJournal(store: store)
        let previous = try XCTUnwrap(lifecycle.load(project: project))
        let replica = try placement(project: project, node: node, service: "api")
        let schedule = try ClusterDownReplicaSchedule(projectUUID: project, waves: [[replica]])
        let teardownOperation = UUID()
        let stopPlan = String(repeating: "f", count: 64)
        let stopBinding = try ClusterAssignmentBinding(assignmentUUID: UUID(), projectUUID: project,
            generation: assignment.generation + 1, fencingToken: UUID(), manifestSHA256: inputs.manifestSHA256,
            placementMapSHA256: inputs.placementMapSHA256, nodePlanSHA256: stopPlan)
        func beginStop() throws -> ClusterInitialUpJournal.Teardown {
            try lifecycle.beginTeardown(operation: teardownOperation, previous: previous, planSHA256: stopPlan,
                options: options, assignments: [node: stopBinding], leaves: [node: leaf], schedule: schedule,
                authority: authority, operatorGeneration: 1, kind: .stop)
        }
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: node,
            placementID: replica.placementID, placementEpoch: 1, assignmentGeneration: assignment.generation)

        let roster = ClusterNodeRepository(store: store)
        let capacity = try SchedulerNodeCapacitySnapshot(nodeID: node, capacity: ResourceVector(["cpu": 8, "memory": 4_294_967_296]),
            generation: 1, observedAt: timestamp)
        let pressure = try SchedulerHostPressureRecord(nodeID: node, posture: SchedulerHostPosture(), generation: 1,
            observedAt: timestamp, evidenceDigest: leaf, policyState: SchedulerHostPressurePolicyState(
                version: SchedulerHostPressurePolicyState.currentVersion, reasonCodes: [.allowed],
                nextHysteresisState: SchedulerHostPressureHysteresisState(posture: .allowed, consecutiveClearObservations: 0, version: 1)))
        let report = try ClusterNodeCapacityReport(capacity: capacity, pressure: pressure, productVersion: HostwrightIdentity.version)
        try roster.recordWorkerReport(report, authenticatedWorker: .init(clusterUUID: authority.clusterUUID, nodeUUID: node,
            certificateGeneration: authority.authorityGeneration, authoritySHA256: authority.authoritySHA256,
            presentedLeaf: .server(leaf)), authority: authority, now: now)
        let status = try XCTUnwrap(roster.load(nameOrUUID: node.uuidString, now: now))
        let pin = ClusterNodeRepository.PlacementPin(name: status.name, metadataDigest: try XCTUnwrap(status.placementMetadataDigest()), report: report)
        let operation = UUID()
        let charge = try ResourceVector(["cpu": 5, "memory": 1_073_741_824])
        let fields: [String: ControlPlaneJSONValue] = ["command": .string("run")]
        let payload = try ControlPlaneCanonicalJSON.encode(ControlPlaneJSONValue.object(fields))
        let planSHA = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let json = try ControlPlaneCanonicalJSON.encode(ControlPlaneJSONValue.object(fields.merging(["planSHA256": .string(planSHA)]) { a, _ in a }))
        func makePlan(_ id: UUID) throws -> ClusterControlRunPlan {
            let owner = RuntimeInventoryOwnershipEvidence(resourceUUID: ClusterWorkerRunIntent.resourceUUID(operationUUID: id),
                projectUUID: project.uuidString.lowercased(), resourceGeneration: 1, projectGeneration: 1,
                providerID: .appleContainerization, providerGeneration: 1, fencingToken: ClusterWorkerRunIntent.fencingToken(operationUUID: id))
            return try ClusterControlRunPlan(operationUUID: id, baseOperationUUID: current.operation, assignment: assignment,
                nodeUUID: node, projectName: "demo", serviceName: "api", ownership: owner, nodePlanSHA256: planSHA, capabilitySHA256: leaf,
                imageDescriptorDigest: "sha256:" + leaf, planJSON: String(decoding: json, as: UTF8.self), authority: options,
                operatorGeneration: 1, serverSHA256: leaf, placementPin: pin, charge: charge,
                dispatchDeadlineMilliseconds: Int64(now.timeIntervalSince1970 * 1_000) + 30_000)
        }
        let plan = try makePlan(operation)
        let competing = try makePlan(UUID())
        let digest = try plan.sha256()
        let journal = ClusterControlRunJournal(store: store)
        try store.schedulerAdmissions.recordNodeCapacity(snapshot: capacity)
        let empty = try XCTUnwrap(journal.capacityInputs(nodes: [node], authority: authority)[node])
        func begin(_ journal: ClusterControlRunJournal, _ plan: ClusterControlRunPlan, confirmation: String) throws -> ClusterControlRunJournal.Saved {
            let inputs = try XCTUnwrap(journal.capacityInputs(nodes: [node], authority: authority)[node])
            return try journal.begin(plan, confirmation: confirmation, authority: authority, capacityInputs: inputs, assignedCharge: .zero)
        }
        XCTAssertThrowsError(try begin(journal, plan, confirmation: leaf))
        XCTAssertEqual(try begin(journal, plan, confirmation: digest).plan, plan)
        if revoked {
            let removals = ClusterWorkerRemovalRepository(store: store)
            let removal = try removals.revokeWorker(node, authority: authority, operationUUID: UUID())
            let reopened = ClusterControlRunJournal(store: SQLiteStateStore(configuration: store.configuration))
            let receipt = ClusterWorkerRunJournal.Receipt(exit: nil, absenceSHA256: leaf,
                finishedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000))
            let exact = ClusterRunRemovalProof.Run(
                reference: .init(projectUUID: project, operationUUID: operation, confirmationSHA256: digest,
                    nativeScope: .init(projectName: plan.projectName, serviceName: plan.serviceName, capabilitySHA256: plan.capabilitySHA256,
                        dispatchDeadlineMilliseconds: plan.dispatchDeadlineMilliseconds)), receipt: receipt)
            XCTAssertEqual(try reopened.runRemovalReferences(removal), [exact.reference])
            let proof = try ClusterRunRemovalProof(removal: removal, runs: [exact])
            XCTAssertThrowsError(try reopened.requireRunnable(plan, authority: authority))
            XCTAssertThrowsError(try reopened.finishRemovedRuns(proof, removal: removal, authenticatedServerSHA256: String(repeating: "c", count: 64))) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .workerDenied)
            }
            let invalid = ClusterRunRemovalProof.Run(reference: .init(projectUUID: project,
                operationUUID: try XCTUnwrap(UUID(uuidString: "FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF")), confirmationSHA256: digest), receipt: receipt)
            let mixed = try ClusterRunRemovalProof(removal: removal, runs: [exact, invalid])
            XCTAssertThrowsError(try reopened.finishRemovedRuns(mixed, removal: removal, authenticatedServerSHA256: leaf)) {
                XCTAssertEqual($0 as? ClusterWorkerRemovalError, .invalidRecord)
            }
            XCTAssertEqual(try reopened.allocation(node: node).runs, charge)
            try reopened.finishRemovedRuns(proof, removal: removal, authenticatedServerSHA256: leaf)
            XCTAssertTrue(try reopened.allocation(node: node).runs.isEmpty)
            XCTAssertEqual(try journal.runRemovalReferences(removal), [exact.reference])
            try journal.finishRemovedRuns(proof, removal: removal, authenticatedServerSHA256: leaf)
            return
        }

        XCTAssertThrowsError(try beginStop()) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        XCTAssertNil(try lifecycle.loadTeardown(following: previous, schedule: schedule, authority: authority, kind: .stop))
        let rollout = ClusterDisruptionPermitRepository(store: store)
        XCTAssertThrowsError(try rollout.reserve(id: UUID(), target: target, operation: previous,
            authority: authority, observations: [], now: now)) {
            XCTAssertEqual($0 as? ClusterDisruptionPermitError, .unresolvedPredecessor, "\($0)")
        }

        let reopened = ClusterControlRunJournal(store: SQLiteStateStore(configuration: store.configuration))
        XCTAssertEqual(try reopened.load(project: project, confirmation: digest, authority: authority)?.plan, plan)
        XCTAssertEqual(try begin(reopened, plan, confirmation: digest).plan, plan)
        XCTAssertThrowsError(try reopened.begin(competing, confirmation: competing.sha256(), authority: authority,
            capacityInputs: empty, assignedCharge: .zero)) {
            XCTAssertEqual($0 as? SchedulerAdmissionError, .staleInput(field: "cluster-run-allocation"))
        }
        XCTAssertNoThrow(try reopened.requireRunnable(plan, authority: authority))
        XCTAssertEqual(try reopened.allocation(node: node).runs, charge)
        XCTAssertEqual(try store.schedulerAdmissions.activeCapacity(nodeID: node), charge)
        XCTAssertEqual(try store.schedulerAdmissions.availableCapacity(nodeID: node)["cpu"], 3)
        let available = try ResourceVector(["cpu": 3, "memory": 3_221_225_472])
        XCTAssertThrowsError(try begin(reopened, competing, confirmation: competing.sha256())) {
            XCTAssertEqual($0 as? SchedulerAdmissionError, .insufficientCapacity(nodeID: node,
                requested: charge, available: available))
        }
        XCTAssertNil(try journal.load(project: project, confirmation: competing.sha256(), authority: authority))
        let exit = RuntimeInventoryInitExit(operationID: operation.uuidString.lowercased(), exitCode: 7)
        let instance = UUID().uuidString.lowercased()
        let receipt = ClusterWorkerRunJournal.Receipt(exit: .init(runtimeInstanceID: instance, initExit: exit),
            absenceSHA256: leaf, finishedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000))
        let wrong = ClusterWorkerRunJournal.Receipt(exit: .init(runtimeInstanceID: instance,
            initExit: .init(operationID: UUID().uuidString.lowercased(), exitCode: 7)),
            absenceSHA256: leaf, finishedAtMilliseconds: receipt.finishedAtMilliseconds)
        XCTAssertThrowsError(try reopened.finish(plan, receipt: wrong, authority: authority))
        XCTAssertEqual(try reopened.allocation(node: node).total, charge)
        XCTAssertEqual(try reopened.finish(plan, receipt: receipt, authority: authority).receipt, receipt)
        XCTAssertEqual(try journal.load(project: project, confirmation: digest, authority: authority)?.receipt, receipt)
        XCTAssertEqual(try begin(journal, plan, confirmation: digest).receipt, receipt)
        XCTAssertEqual(try reopened.allocation(node: node).total, .zero)
        XCTAssertEqual(try begin(reopened, competing, confirmation: competing.sha256()).plan, competing)
        let competingID = "cluster-control-run:\(competing.operationUUID.uuidString.lowercased())"
        let competingLedger = try store.withValidatedConnection { connection in
            let saved = try XCTUnwrap(connection.query("""
                SELECT id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted
                FROM operation_ledger WHERE id = ?
                """, bindings: [.text(competingID)]).first)
            try connection.run("DELETE FROM operation_ledger WHERE id = ?", bindings: [.text(competingID)])
            return saved
        }
        XCTAssertThrowsError(try reopened.allocation(node: node)) {
            XCTAssertEqual($0 as? SchedulerAdmissionError, .stateInvariant("cluster-run-capacity-charge"))
        }
        try store.withValidatedConnection { connection in
            try connection.run("""
                INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                bindings: competingLedger.map { $0.map(SQLiteValue.text) ?? .null })
        }
        _ = try reopened.finish(competing, receipt: .init(exit: nil, absenceSHA256: leaf,
            finishedAtMilliseconds: receipt.finishedAtMilliseconds), authority: authority)
        XCTAssertEqual(try beginStop().entry.operationUUID, teardownOperation)
        let late = try makePlan(UUID())
        let lateDigest = try late.sha256()
        XCTAssertThrowsError(try begin(reopened, late, confirmation: lateDigest)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        XCTAssertNil(try reopened.load(project: project, confirmation: lateDigest, authority: authority))
    }

    func testDownReceiptsAdvanceExactWavesAcrossReopenWithoutRepeatingVerifiedNodes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-down-receipts-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let subject = "operator"
        let code = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-down-journal",
                                codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        let now = ISO8601DateFormatter().string(from: Date())
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: code,
                                                    declaredBySubjectID: subject, declaredAt: now, updatedAt: now))
        let authority = try controlAuthority(store)
        let project = UUID()
        let first = UUID()
        let second = UUID()
        let firstLeaf = String(repeating: "a", count: 64)
        let secondLeaf = String(repeating: "b", count: 64)
        let leaves = [first: firstLeaf, second: secondLeaf]
        for (node, leaf) in leaves {
            try installWorker(node, leaf: leaf, store: store)
        }

        let placements = [
            try placement(project: project, node: first, service: "web"),
            try placement(project: project, node: second, service: "sidecar"),
            try placement(project: project, node: first, service: "db"),
        ]
        let schedule = try ClusterDownReplicaSchedule(projectUUID: project, waves: [[placements[0], placements[1]], [placements[2]]])
        let mapRows = zip(placements, ["web", "sidecar", "db"]).map { placement, name in
            ["nodeUUID": placement.nodeUUID.uuidString, "serviceName": name, "epoch": 1, "replicaIndex": 0] as [String: Any]
        }
        let map = try JSONSerialization.data(withJSONObject: ["projectUUID": project.uuidString, "replicas": mapRows], options: .sortedKeys)
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: "project: teardown",
                                                        canonicalPlacementMapJSON: String(decoding: map, as: UTF8.self))
        let options = ClusterInitialUpJournal.Options(authority: authority, subject: subject, timeoutSeconds: 15, parallelism: 2)
        let journal = ClusterInitialUpJournal(store: store)
        try installCompletedUp(project: project, nodes: Set(leaves.keys), inputs: inputs, options: options, store: store)
        let previous = try XCTUnwrap(journal.load(project: project))
        let operation = UUID()
        let planHash = String(repeating: "d", count: 64)
        let assignments = try previous.assignments.mapValues { binding in
            try ClusterAssignmentBinding(
                assignmentUUID: UUID(), projectUUID: project, generation: binding.generation + 1,
                fencingToken: UUID(), manifestSHA256: binding.manifestSHA256,
                placementMapSHA256: binding.placementMapSHA256, nodePlanSHA256: planHash
            )
        }

        func record(_ journal: ClusterInitialUpJournal, _ wave: Int, _ placement: ClusterOwnershipPlacement,
                    leaf: String? = nil, operatorGeneration: Int = 1, latency: UInt64? = nil) throws -> ClusterInitialUpJournal.Teardown {
            let node = placement.nodeUUID
            return try journal.recordTeardownReceipt(
                operation: operation, wave: wave, node: node, binding: XCTUnwrap(assignments[node]),
                placements: [placement.placementID], leaf: XCTUnwrap(leaf ?? leaves[node]), schedule: schedule, authority: authority,
                operatorGeneration: operatorGeneration, latencyMilliseconds: latency
            )
        }

        func completions(_ store: SQLiteStateStore) throws -> [ClusterEventPayload] {
            try store.events.loadAll().filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
                .compactMap(ClusterEventPayload.decode).filter { $0.clusterOperationUUID == operation }
        }

        XCTAssertThrowsError(try journal.beginTeardown(operation: operation, previous: previous, planSHA256: planHash,
            options: options, assignments: assignments, leaves: leaves, schedule: schedule, authority: authority, operatorGeneration: 2)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
        }
        XCTAssertNil(try journal.loadTeardown(project: project, schedule: schedule, authority: authority))
        let initial = try journal.beginTeardown(operation: operation, previous: previous, planSHA256: planHash,
            options: options, assignments: assignments, leaves: leaves, schedule: schedule, authority: authority, operatorGeneration: 1)
        XCTAssertEqual(initial.previousOperationUUID, previous.operationUUID)
        XCTAssertEqual(initial.nextWave, 0)
        let removalNodes = try assignments.map { node, binding in
            ClusterInitialUpJournal.RemovalPlan.Node(nodeUUID: node, binding: try ClusterAssignmentOffer(
                assignmentUUID: UUID(), projectUUID: project, generation: binding.generation + 1, fencingToken: UUID(), inputs: inputs
            ).confirmed(nodePlanSHA256: String(repeating: "f", count: 64)), serverSHA256: leaves[node])
        }
        let removal = try ClusterInitialUpJournal.RemovalPlan(projectUUID: project, operationUUID: UUID(),
            downOperationUUID: operation, downPlanSHA256: planHash, downScheduleSHA256: schedule.sha256(),
            options: options, operatorGeneration: 1, nodes: removalNodes)
        let confirmation = try removal.sha256()
        XCTAssertThrowsError(try journal.beginRemoval(removal, confirmation: confirmation, schedule: schedule, authority: authority)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        XCTAssertNil(try journal.loadRemoval(project: project, schedule: schedule, authority: authority))

        let status = try XCTUnwrap(journal.projectStatus(project: project, authority: authority))
        XCTAssertEqual(status.operation, operation)
        XCTAssertEqual(status.operationKind, "down")
        XCTAssertEqual(status.nodes.mapValues(\.binding), assignments)
        XCTAssertTrue(status.nodes.values.allSatisfy { $0.outcome == .pending })
        XCTAssertThrowsError(try journal.record(operation: previous.operationUUID, project: project, node: first,
            outcome: .init(status: .executed), authority: authority)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        XCTAssertThrowsError(try record(journal, 1, placements[2]))
        XCTAssertThrowsError(try record(journal, 0, placements[0], leaf: secondLeaf))
        XCTAssertThrowsError(try record(journal, 0, .init(nodeUUID: first, placementID: UUID(), epoch: 1)))
        XCTAssertThrowsError(try record(journal, 0, placements[0], operatorGeneration: 2)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
        }
        XCTAssertEqual(try journal.loadTeardown(project: project, schedule: schedule, authority: authority), initial)

        let partial = try record(journal, 0, placements[1], latency: 17)
        XCTAssertEqual(partial.nextWave, 0)
        XCTAssertEqual(partial.verifiedNodesInWave, [second])
        XCTAssertEqual(partial.entry.outcomes[second]?.status, .executed)
        XCTAssertEqual(try completions(store).map(\.assignmentLatencyMilliseconds), [17])
        let reopenedStore = SQLiteStateStore(configuration: store.configuration)
        let reopened = ClusterInitialUpJournal(store: reopenedStore)
        XCTAssertEqual(try reopened.loadTeardown(project: project, schedule: schedule, authority: authority), partial)
        XCTAssertEqual(try record(reopened, 0, placements[1], latency: 999), partial)
        XCTAssertEqual(try completions(reopenedStore).map(\.assignmentLatencyMilliseconds), [17])
        XCTAssertEqual(try reopened.beginTeardown(
            operation: operation, previous: previous, planSHA256: planHash, options: options,
            assignments: assignments, leaves: leaves, schedule: schedule, authority: authority
        ), partial)
        XCTAssertThrowsError(try reopened.beginTeardown(
            operation: UUID(), previous: previous, planSHA256: planHash, options: options,
            assignments: assignments, leaves: leaves, schedule: schedule, authority: authority
        ))

        let next = try record(reopened, 0, placements[0], latency: 25)
        XCTAssertEqual(next.nextWave, 1)
        XCTAssertEqual(next.entry.outcomes[first]?.status, .pending)
        XCTAssertEqual(next.entry.outcomes[second]?.status, .executed)
        XCTAssertEqual(try completions(reopenedStore).map(\.assignmentLatencyMilliseconds), [17])
        XCTAssertEqual(try record(reopened, 0, placements[1]), next)
        let complete = try record(reopened, 1, placements[2], latency: 29)
        XCTAssertEqual(complete.nextWave, 2)
        XCTAssertEqual(complete.entry.outcomes.values.map(\.status), [.executed, .executed])
        XCTAssertEqual(try record(reopened, 1, placements[2]), complete)
        let events = try completions(reopenedStore)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first(where: { $0.nodeUUID == first })?.assignmentLatencyMilliseconds, 29)
        XCTAssertEqual(events.first(where: { $0.nodeUUID == second })?.assignmentLatencyMilliseconds, 17)
        let outOfOrder = try ClusterDownReplicaSchedule(projectUUID: project, waves: schedule.waves.reversed())
        XCTAssertThrowsError(try reopened.loadTeardown(project: project, schedule: outOfOrder, authority: authority))

        XCTAssertThrowsError(try reopened.beginRemoval(removal, confirmation: planHash, schedule: schedule, authority: authority)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding)
        }
        let saved = try reopened.beginRemoval(removal, confirmation: confirmation, schedule: schedule, authority: authority)
        XCTAssertTrue(saved.completedNodes.isEmpty)
        let selected = try XCTUnwrap(removal.nodes.first(where: { $0.nodeUUID == second }))
        let wrongLeaf = ClusterInitialUpJournal.RemovalPlan.Node(nodeUUID: selected.nodeUUID, binding: selected.binding, serverSHA256: firstLeaf)
        XCTAssertThrowsError(try reopened.recordRemovalReceipt(removal, node: wrongLeaf, schedule: schedule, authority: authority)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        func updateDependencyLeaf(_ leaf: String) throws {
            try reopenedStore.withValidatedConnection {
                try $0.run("UPDATE cluster_nodes SET server_certificate_sha256 = ? WHERE node_uuid = ?",
                           bindings: [.text(leaf), .text(first.uuidString.lowercased())])
            }
        }
        try updateDependencyLeaf(String(repeating: "e", count: 64))
        XCTAssertThrowsError(try reopened.recordRemovalReceipt(removal, node: selected, schedule: schedule,
            authority: authority, requiringWorkers: [first]))
        XCTAssertEqual(try reopened.loadRemoval(project: project, schedule: schedule, authority: authority), saved)
        XCTAssertFalse(try completions(reopenedStore).contains { $0.clusterOperationUUID == removal.operationUUID })
        try updateDependencyLeaf(firstLeaf)
        let done = try reopened.recordRemovalReceipt(removal, node: selected, schedule: schedule, authority: authority,
                                                     requiringWorkers: [first], latencyMilliseconds: 8)
        XCTAssertEqual(done.completedNodes, [selected.nodeUUID])
        let again = ClusterInitialUpJournal(store: SQLiteStateStore(configuration: store.configuration))
        XCTAssertEqual(try again.loadRemoval(project: project, schedule: schedule, authority: authority), done)
        XCTAssertEqual(try again.beginRemoval(removal, confirmation: confirmation, schedule: schedule, authority: authority), done)
        XCTAssertEqual(try again.recordRemovalReceipt(removal, node: selected, schedule: schedule, authority: authority), done)
        let remaining = try XCTUnwrap(removal.nodes.first(where: { $0.nodeUUID == first }))
        let finished = try again.recordRemovalReceipt(removal, node: remaining, schedule: schedule, authority: authority)
        XCTAssertEqual(finished.completedNodes, [first, second])
        let removalEvents = try store.events.loadAll().filter { $0.type == ClusterEventKind.assignmentCompleted.rawValue }
            .compactMap(ClusterEventPayload.decode).filter { $0.clusterOperationUUID == removal.operationUUID }
        XCTAssertEqual(removalEvents.map(\.nodeUUID), [second, first])
        XCTAssertEqual(removalEvents.first?.assignmentLatencyMilliseconds, 8)
        XCTAssertThrowsError(try again.loadRemoval(project: project, schedule: outOfOrder, authority: authority))
    }

    func testControlRemovalRequiresTheExactVerifiedIntentAndReleasedOwnership() throws {
        try checkControlSuccessor(start: false)
    }

    func testRetainedStartRequiresCompletedDownAndReplaysTheExactVerifiedIntent() throws {
        try checkControlSuccessor(start: true)
    }

    private func checkControlSuccessor(start: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hw-control-rm-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
        try store.migrate()
        let authority = try controlAuthority(store)
        let subject = "removal-operator"
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let peer = CodeIdentity(teamIdentifier: "TESTTEAM01", signingIdentifier: "hostwright-control-rm-fixture",
            codeDirectoryHash: String(repeating: "a", count: 40), validationMode: .installedRequirement)
        try store.controlIdentities.bootstrap(.init(subjectID: subject, userID: 501, codeIdentity: peer,
            declaredBySubjectID: subject, declaredAt: timestamp, updatedAt: timestamp))

        let project = UUID()
        let node = authority.controlNodeUUID
        let placement = try placement(project: project, node: node, service: "web")
        let schedule = try ClusterDownReplicaSchedule(projectUUID: project, waves: [[placement]])
        let scheduleHash = try schedule.sha256()
        let map = try JSONSerialization.data(withJSONObject: ["projectUUID": project.uuidString,
            "replicas": [["nodeUUID": node.uuidString, "serviceName": "web", "replicaIndex": 0, "epoch": 1]]])
        let inputs = try ClusterAssignmentRecoveryInputs(canonicalManifest: "project: removal",
            canonicalPlacementMapJSON: String(decoding: map, as: UTF8.self))
        let path = root.appendingPathComponent("hostwright.yaml").path
        let options = ClusterInitialUpJournal.Options(authority: authority, subject: subject, timeoutSeconds: 30,
            parallelism: 1, controlManifestPath: path)
        try installCompletedUp(project: project, nodes: [node], inputs: inputs, options: options, store: store)
        let journal = ClusterInitialUpJournal(store: store)
        let previous = try XCTUnwrap(journal.load(project: project))
        func binding(_ generation: Int64, digest: String) throws -> ClusterAssignmentBinding {
            try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: generation,
                fencingToken: UUID(), inputs: inputs).confirmed(nodePlanSHA256: digest)
        }
        func intent(command: String, binding: ClusterAssignmentBinding, operation: UUID) -> OperationGroupRecord {
            OperationGroupRecord(id: UUID().uuidString.lowercased(), operationID: operation.uuidString.lowercased(),
                groupKind: "lifecycle-v1", projectID: "project-removal", serviceName: nil, plannedActionType: command,
                status: .interrupted, groupIdempotencyKey: binding.nodePlanSHA256, planHash: binding.nodePlanSHA256,
                checkpoint: "intent-persisted", lockOwner: nil, lockExpiresAt: nil, rollbackAvailable: false,
                manualRecoveryHintRedacted: "", createdAt: timestamp, updatedAt: timestamp, metadataJSONRedacted: "{}",
                fencingToken: binding.fencingToken.uuidString.lowercased(), intentJSONRedacted: "{}")
        }
        let downOperation = UUID()
        let down = try binding(2, digest: String(repeating: "a", count: 64))
        let downPlan = String(repeating: "b", count: 64)
        _ = try journal.beginTeardown(operation: downOperation, previous: previous, planSHA256: downPlan, options: options,
            assignments: [node: down], leaves: [:], schedule: schedule, authority: authority, operatorGeneration: 1,
            controlIntent: intent(command: "down", binding: down, operation: downOperation))
        let successor = try binding(3, digest: String(repeating: "c", count: 64))
        let startNode = ClusterInitialUpJournal.RetainedStartPlan.Node(nodeUUID: node, binding: successor, serverSHA256: nil)
        let startPlan = ClusterInitialUpJournal.RetainedStartPlan(projectUUID: project, operationUUID: UUID(),
            previousOperationUUID: previous.operationUUID, teardownOperationUUID: downOperation, teardownKind: .down,
            teardownPlanSHA256: downPlan, teardownScheduleSHA256: scheduleHash, options: options, operatorGeneration: 1, nodes: [startNode])
        let startIntent = intent(command: "start", binding: successor, operation: startPlan.operationUUID)
        let startDigest = try startPlan.sha256()
        if start {
            XCTAssertThrowsError(try journal.beginRetainedStart(startPlan, confirmation: startDigest, schedule: schedule,
                authority: authority, controlIntent: startIntent)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
        }
        _ = try journal.recordVerifiedControlTeardownReceipt(binding: down, operation: downOperation,
            predecessor: XCTUnwrap(previous.assignments[node]), previousOperation: previous.operationUUID, wave: 0,
            placements: [placement.placementID], schedule: schedule, manifestPath: path, authority: authority,
            operatorGeneration: 1, latencyMilliseconds: nil)

        XCTAssertTrue(try journal.placementUsage(on: [node], authority: authority).isEmpty)

        let removal = successor
        let target = ClusterInitialUpJournal.RemovalPlan.Node(nodeUUID: node, binding: removal, serverSHA256: nil)
        let plan = ClusterInitialUpJournal.RemovalPlan(projectUUID: project, operationUUID: UUID(), downOperationUUID: downOperation,
            downPlanSHA256: downPlan, downScheduleSHA256: scheduleHash, options: options, operatorGeneration: 1, nodes: [target])
        let digest = try plan.sha256()
        let savedIntent = intent(command: "rm", binding: removal, operation: plan.operationUUID)
        if start {
            XCTAssertThrowsError(try journal.beginRetainedStart(startPlan, confirmation: downPlan, schedule: schedule,
                authority: authority, controlIntent: startIntent)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding)
            }
            let pending = try journal.beginRetainedStart(startPlan, confirmation: startDigest, schedule: schedule,
                authority: authority, controlIntent: startIntent)
            XCTAssertEqual(try journal.placementUsage(on: [node], authority: authority).map(\.projectUUID), [project])
            XCTAssertTrue(pending.completedNodes.isEmpty)
            XCTAssertNil(try journal.teardownBase(project: project, authority: authority))
            XCTAssertThrowsError(try journal.beginRemoval(plan, confirmation: digest, schedule: schedule,
                authority: authority, controlIntent: savedIntent)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            let reopenedStore = SQLiteStateStore(path: root.appendingPathComponent("control.sqlite").path)
            let reopened = ClusterInitialUpJournal(store: reopenedStore)
            XCTAssertEqual(try reopened.loadRetainedStart(project: project, after: downOperation, schedule: schedule, authority: authority), pending)
            XCTAssertEqual(try reopened.beginRetainedStart(startPlan, confirmation: startDigest, schedule: schedule,
                authority: authority, controlIntent: startIntent), pending)
            XCTAssertEqual(try reopened.requireControlStart(startPlan, binding: successor, schedule: schedule, authority: authority).binding, successor)
            XCTAssertThrowsError(try reopened.recordRetainedStartReceipt(startPlan, node: startNode, schedule: schedule, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            _ = try reopenedStore.operationGroups.resumeInterrupted(groupID: startIntent.id, expectedFencingToken: startIntent.fencingToken,
                lockOwner: "control-start-fixture", lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)), updatedAt: timestamp)
            try reopenedStore.operationGroups.finish(groupID: startIntent.id, status: .succeeded, checkpoint: "verified",
                manualRecoveryHintRedacted: "", updatedAt: timestamp, metadataJSONRedacted: "{}")
            let completed = try reopened.recordRetainedStartReceipt(startPlan, node: startNode, schedule: schedule, authority: authority)
            XCTAssertEqual(completed.completedNodes, [node])
            XCTAssertEqual(try reopened.recordRetainedStartReceipt(startPlan, node: startNode, schedule: schedule, authority: authority), completed)
            let nextBase = try XCTUnwrap(reopened.teardownBase(project: project, authority: authority))
            XCTAssertEqual(nextBase.operationUUID, startPlan.operationUUID)
            XCTAssertEqual(nextBase.assignments[node], successor)
            try reopenedStore.withValidatedConnection {
                try $0.run("""
                    UPDATE cluster_operation_groups SET execution_options_json = json_set(execution_options_json, '$.previousOperationUUID', ?)
                    WHERE cluster_operation_uuid = ?
                    """, bindings: [.text(UUID().uuidString.lowercased()), .text(downOperation.uuidString.lowercased())])
            }
            XCTAssertThrowsError(try reopened.projectStatus(project: project, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding)
            }
            return
        }
        XCTAssertThrowsError(try journal.beginRemoval(plan, confirmation: digest, schedule: schedule, authority: authority))
        _ = try journal.beginRemoval(plan, confirmation: digest, schedule: schedule, authority: authority, controlIntent: savedIntent)
        XCTAssertThrowsError(try journal.beginRetainedStart(startPlan, confirmation: startDigest, schedule: schedule,
            authority: authority, controlIntent: startIntent)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        XCTAssertEqual(try store.operationGroups.latest(groupIdempotencyKey: removal.nodePlanSHA256), savedIntent)
        let assignment = try journal.requireControlRemoval(plan, binding: removal, schedule: schedule, authority: authority)
        XCTAssertEqual(assignment.binding, removal)
        XCTAssertEqual(assignment.clusterOperationUUID, plan.operationUUID)
        XCTAssertThrowsError(try journal.recordRemovalReceipt(plan, node: target, schedule: schedule, authority: authority)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }

        let owner = OwnershipRecord(id: UUID().uuidString.lowercased(), resourceIdentifier: "hostwright-removal-web",
            resourceType: "container", projectID: nil, serviceName: "web", runtimeAdapter: "apple-container-cli",
            createdAt: timestamp, observedAt: timestamp, cleanupEligible: true, metadataJSONRedacted: "{}",
            projectResourceUUID: project.uuidString.lowercased(), clusterPlacement: placement)
        try store.ownership.upsert(owner)
        _ = try store.operationGroups.resumeInterrupted(groupID: savedIntent.id, expectedFencingToken: savedIntent.fencingToken,
            lockOwner: "control-rm-fixture", lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)),
            updatedAt: timestamp)
        try store.operationGroups.finish(groupID: savedIntent.id, status: .succeeded, checkpoint: "verified",
            manualRecoveryHintRedacted: "", updatedAt: timestamp, metadataJSONRedacted: "{}")
        XCTAssertThrowsError(try journal.recordRemovalReceipt(plan, node: target, schedule: schedule, authority: authority)) {
            XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
        }
        try store.withValidatedConnection {
            try $0.run("DELETE FROM ownership_records WHERE id = ?", bindings: [.text(owner.id)])
        }
        let completed = try journal.recordRemovalReceipt(plan, node: target, schedule: schedule, authority: authority)
        XCTAssertEqual(completed.completedNodes, [node])
        try store.withValidatedConnection { try $0.run("UPDATE cluster_identity SET membership_epoch = membership_epoch + 1 WHERE singleton = 1") }
        let refreshed = try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
        XCTAssertNil(try journal.teardownBase(project: project, authority: refreshed))
        XCTAssertEqual(try journal.stoppedPredecessorForStatus(project: project, operation: downOperation, authority: refreshed), previous)
    }

    private func placement(project: UUID, node: UUID, service: String) throws -> ClusterOwnershipPlacement {
        let identifier = ClusterOwnershipPlacement.identifier(
            projectUUID: project, service: service, replicaIndex: 0, nodeUUID: node, epoch: 1
        )
        return try .init(nodeUUID: node, placementID: XCTUnwrap(UUID(uuidString: identifier)), epoch: 1)
    }

    private func controlAuthority(_ store: SQLiteStateStore) throws -> ClusterWorkerRemovalAuthority {
        _ = try ClusterControlIdentityRepository(store: store).initialize(
            productVersion: HostwrightIdentity.version, hasPersistedCredentials: { false }, recover: { _, _ in nil }
        ) { cluster, control in
            try ClusterControlCertificate(clusterUUID: cluster, nodeUUID: control, generation: 1, authorityDER: Data([1]))
        }
        return try XCTUnwrap(ClusterWorkerRemovalRepository(store: store).controlAuthority())
    }

    private func installWorker(_ node: UUID, leaf: String, store: SQLiteStateStore) throws {
        try store.withValidatedConnection {
            try $0.run("""
                INSERT INTO cluster_nodes
                    (node_uuid, name, role, address, condition, versions_json, certificate_generation,
                     leaf_expires_at_ms, server_certificate_sha256, client_certificate_sha256)
                VALUES (?, ?, 'worker', '127.0.0.1:4431', 'Ready', '{}', 1, ?, ?, ?)
                """, bindings: [.text(node.uuidString.lowercased()), .text("worker-\(node.uuidString.lowercased())"),
                                .int64(Int64(Date().timeIntervalSince1970 * 1_000) + 600_000), .text(leaf),
                                .text(String(repeating: "c", count: 64))])
        }
    }

    private func installCompletedUp(
        project: UUID, nodes: Set<UUID>, inputs: ClusterAssignmentRecoveryInputs, options: ClusterInitialUpJournal.Options,
        store: SQLiteStateStore
    ) throws {
        let operation = SQLiteValue.text(UUID().uuidString.lowercased())
        let projectKey = SQLiteValue.text(project.uuidString.lowercased())
        let plan = SQLiteValue.text(String(repeating: "e", count: 64))
        let outcomes = Dictionary(uniqueKeysWithValues: nodes.map {
            ($0.uuidString.lowercased(), ClusterInitialUpJournal.Outcome(status: .executed))
        })
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run("""
                    INSERT INTO cluster_operation_groups
                        (cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                         canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json)
                    VALUES (?, ?, ?, 'start', 'up', ?, ?, ?, ?)
                    """, bindings: [
                        operation, projectKey, plan, .text(inputs.canonicalManifest), .text(inputs.canonicalPlacementMapJSON),
                        .text(String(decoding: try ControlPlaneCanonicalJSON.encode(options), as: UTF8.self)),
                        .text(String(decoding: try ControlPlaneCanonicalJSON.encode(outcomes), as: UTF8.self))
                    ])
                for node in nodes {
                    try connection.run("""
                        INSERT INTO cluster_assignments
                            (assignment_uuid, cluster_operation_uuid, project_uuid, node_uuid, generation, fencing_token,
                             slice_sha256, manifest_sha256, node_plan_sha256, state)
                        VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, 'executed')
                        """, bindings: [
                            .text(UUID().uuidString.lowercased()), operation, projectKey, .text(node.uuidString.lowercased()),
                            .text(UUID().uuidString.lowercased()), .text(inputs.placementMapSHA256), .text(inputs.manifestSHA256), plan
                        ])
                }
            }
        }
    }
}
