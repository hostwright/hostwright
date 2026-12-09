import CryptoKit
import Foundation
import HostwrightCore
import HostwrightObservability
@testable import HostwrightState
@testable import HostwrightRuntime
import XCTest

extension HostwrightStateTests {
    func testWorkerResetRequiresExactRunAbsenceAfterReopen() throws {
        try checkWorkerResetRunProof(revoked: false)
    }

    func testRevokedWorkerResetSavesExactRunProofAfterVerifiedAbsence() throws {
        try checkWorkerResetRunProof(revoked: true)
    }

    func testRevokedWorkerResetReplaysOnlyRequestedTerminalRunReceipt() throws {
        try checkWorkerResetRunProof(revoked: true, alreadyFinished: true)
    }

    func testRevokedWorkerResetPreservesRunExitAfterLostStartReply() throws {
        try checkWorkerResetRunProof(revoked: true, lostStartReply: true)
    }

    func testRevokedWorkerResetRequiresFencedNativeAbsenceForAnUnadmittedOrClaimedRun() throws {
        try checkWorkerResetRunProof(revoked: true, absence: .unadmitted)
        try checkWorkerResetRunProof(revoked: true, absence: .claimed)
    }

    func testRevokedWorkerResetResumesExactFreshRunSecretRemoval() throws {
        try checkWorkerResetRunProof(revoked: true, fresh: true)
    }

    private enum RemovalAbsence { case unadmitted, claimed }

    private func checkWorkerResetRunProof(
        revoked: Bool, alreadyFinished: Bool = false, lostStartReply: Bool = false, absence: RemovalAbsence? = nil, fresh: Bool = false
    ) throws {
        try withTemporaryStore { store, _ in
            let member = AssignmentMember()
            let (intent, assignment, authority) = try prepareWorkerRun(store, member: member,
                secretNames: fresh ? ["API_TOKEN"] : nil, fresh: fresh)
            let credentialOwner = UUID()
            try store.withValidatedConnection { connection in
                try connection.run("""
                    UPDATE cluster_membership SET credential_owner_uuid = ?, server_certificate_sha256 = ?,
                        client_certificate_sha256 = ?, ca_der_base64 = ? WHERE singleton = 1
                    """, bindings: [.text(credentialOwner.uuidString.lowercased()), .text(String(repeating: "b", count: 64)),
                        .text(String(repeating: "c", count: 64)), .text(member.caDER.base64EncodedString())])
                try connection.run("""
                    INSERT INTO cluster_worker_credential_owners (owner_uuid, cluster_uuid, node_uuid, authority_generation)
                    VALUES (?, ?, ?, 1)
                    """, bindings: [.text(credentialOwner.uuidString.lowercased()), .text(member.cluster.uuidString.lowercased()),
                        .text(member.worker.uuidString.lowercased())])
            }
            let run = ClusterWorkerRunJournal(store: store)
            let absent = try runInventory(intent)
            let instance = UUID()
            let exit = RuntimeInventoryInitExit(operationID: intent.operationUUID.uuidString.lowercased(), exitCode: 0)
            let present = try runInventory(intent, instance: instance)
            if absence != .unadmitted {
                _ = try run.admit(intent, assignment: assignment, authority: .worker(authority), requireLink: {})
                for binding in try intent.secretBindings() {
                    try run.markSecretInstalled(binding, intent: intent, assignment: assignment, authority: .worker(authority), requireLink: {})
                }
                XCTAssertTrue(try run.claimCreate(intent, assignment: assignment, authority: .worker(authority), inventory: absent, requireLink: {}))
                if absence != .claimed {
                    XCTAssertEqual(try run.observe(intent, assignment: assignment, authority: .worker(authority),
                        inventory: present, requireLink: {}), .starting(instance))
                }
            }

            var priorReceipt: ClusterWorkerRunJournal.Receipt?
            if alreadyFinished {
                _ = try run.observe(intent, assignment: assignment, authority: .worker(authority),
                    inventory: runInventory(intent, instance: instance, exit: exit), requireLink: {})
                let phase = try run.observe(intent, assignment: assignment, authority: .worker(authority),
                    inventory: absent, requireLink: {})
                guard case .finished(let saved) = phase else { return XCTFail("Expected a completed Run before removal.") }
                priorReceipt = saved
            }
            let resets = ClusterWorkerResetRepository(store: store)
            let plan = try resets.preview()
            if alreadyFinished || absence == .unadmitted {
                XCTAssertTrue(plan.targets.isEmpty)
            } else {
                let target = try XCTUnwrap(plan.targets.first)
                XCTAssertEqual(plan.targets.count, 1)
                XCTAssertEqual(target.run?.nativeInstanceUUID, absence == .claimed ? nil : instance)
                XCTAssertEqual(target.ownership, intent.ownership)
                if absence != .claimed {
                    XCTAssertThrowsError(try target.matchingRunContainer(in: runInventory(intent, instance: UUID())))
                }
            }
            let digest = try plan.sha256()
            let removal: ClusterWorkerRemovalIntent? = revoked ? ClusterWorkerRemovalIntent(id: UUID(), clusterUUID: member.cluster,
                controlNodeUUID: member.control, workerUUID: member.worker, authorityGeneration: 1, authoritySHA256: member.ca,
                previousEpoch: 1, revokedEpoch: 2, revokedAtMilliseconds: 1,
                activeLeaves: .init(serverSHA256: String(repeating: "b", count: 64), clientSHA256: String(repeating: "c", count: 64)),
                rotation: nil) : nil
            let reset = try removal.map { try resets.stageRemoval($0, requireRunProofAck: true) } ?? resets.stageOffline(confirmation: digest)
            if lostStartReply {
                let target = try XCTUnwrap(plan.targets.first)
                let otherExit = RuntimeInventoryInitExit(operationID: UUID().uuidString.lowercased(), exitCode: 0)
                XCTAssertThrowsError(try resets.recordRunExit(target, reset: reset,
                    inventory: runInventory(intent, instance: instance, exit: otherExit)))
                XCTAssertThrowsError(try resets.recordRunExit(target, reset: reset,
                    inventory: runInventory(intent, instance: UUID(), exit: exit)))
                let exited = try runInventory(intent, instance: instance, exit: exit)
                try resets.recordRunExit(target, reset: reset, inventory: exited)
                try resets.recordRunExit(target, reset: reset, inventory: exited)
                let conflicting = RuntimeInventoryInitExit(operationID: exit.operationID, exitCode: 1)
                XCTAssertThrowsError(try resets.recordRunExit(target, reset: reset,
                    inventory: runInventory(intent, instance: instance, exit: conflicting)))
            }
            let reopened = ClusterWorkerResetRepository(store: SQLiteStateStore(configuration: store.configuration))
            XCTAssertEqual(try reopened.pendingPlan(for: reset), plan)
            if let removal {
                let reference = ClusterRunRemovalProof.Reference(projectUUID: intent.assignment.projectUUID,
                    operationUUID: intent.operationUUID, confirmationSHA256: intent.confirmationSHA256,
                    nativeScope: .init(projectName: intent.projectName, serviceName: intent.serviceName, capabilitySHA256: intent.capabilitySHA256,
                        dispatchDeadlineMilliseconds: intent.dispatchDeadlineMilliseconds))
                XCTAssertTrue(try reopened.awaitingRunProofAck())
                XCTAssertThrowsError(try reopened.credentialOwners(for: reset))
                if !alreadyFinished {
                    XCTAssertThrowsError(try reopened.prepareRunRemovalProof(reset, references: [reference], inventory: present))
                }
                XCTAssertNil(try reopened.runRemovalProof(for: removal))
                let unknown = ClusterRunRemovalProof.Reference(projectUUID: reference.projectUUID,
                    operationUUID: UUID(), confirmationSHA256: reference.confirmationSHA256)
                let references = [reference, unknown].sorted { $0.operationUUID.uuidString < $1.operationUUID.uuidString }
                if fresh {
                    let binding = try XCTUnwrap(intent.secretBindings().first)
                    XCTAssertEqual(plan.runSecrets, [binding])
                    XCTAssertThrowsError(try reopened.prepareRunRemovalProof(reset, references: references, inventory: absent))
                    XCTAssertEqual(try reopened.prepareRunSecretRemoval(for: reset), binding)
                    let different = try ClusterRunSecretBinding(operationUUID: UUID(), workloadUUID: binding.workloadUUID, name: binding.name)
                    XCTAssertThrowsError(try reopened.recordRunSecretRemoval(different, reset: reset))
                    let resumed = ClusterWorkerResetRepository(store: SQLiteStateStore(configuration: store.configuration))
                    XCTAssertEqual(try resumed.pendingPlan(for: reset), plan)
                    XCTAssertEqual(try resumed.prepareRunSecretRemoval(for: reset), binding)
                    try resumed.recordRunSecretRemoval(binding, reset: reset)
                    try resumed.recordRunSecretRemoval(binding, reset: reset)
                    XCTAssertNil(try resumed.prepareRunSecretRemoval(for: reset))
                }
                let proof: ClusterRunRemovalProof
                if absence != nil {
                    let expired = Date(timeIntervalSince1970: Double(intent.dispatchDeadlineMilliseconds + 100) / 1_000)
                    XCTAssertEqual(try reopened.runRemovalAbsenceTargets(reset, references: references), [reference])
                    XCTAssertThrowsError(try reopened.prepareRunRemovalProof(reset, references: references, inventory: absent, now: expired))
                    XCTAssertThrowsError(try reopened.verifyRunRemovalAbsence(reset, reference: reference, inventory: absent))
                    XCTAssertThrowsError(try reopened.verifyRunRemovalAbsence(reset, reference: reference, inventory: present, now: expired))
                    let receipt = try reopened.verifyRunRemovalAbsence(reset, reference: reference, inventory: absent, now: expired)
                    proof = try reopened.prepareRunRemovalProof(reset, references: references, inventory: absent,
                        fencedAbsence: [reference: receipt], now: expired)
                } else {
                    proof = try reopened.prepareRunRemovalProof(reset, references: references, inventory: alreadyFinished ? nil : absent)
                }
                XCTAssertEqual(proof.runs.map(\.reference), [reference])
                if let priorReceipt {
                    XCTAssertEqual(proof.runs.first?.receipt, priorReceipt)
                    XCTAssertThrowsError(try reopened.prepareRunRemovalProof(reset, references: [unknown], inventory: nil))
                }
                if lostStartReply {
                    XCTAssertEqual(proof.runs.first?.receipt.exit,
                        RuntimeExitedInstance(runtimeInstanceID: instance.uuidString.lowercased(), initExit: exit))
                }
                XCTAssertEqual(try resets.runRemovalProof(for: removal), proof)
                try reopened.acknowledgeRunRemovalProof(proof, reset: reset)
            }
            let owner = try XCTUnwrap(reopened.credentialOwners(for: reset).first)
            XCTAssertEqual(owner.id, credentialOwner)
            try reopened.recordCredentialRemoval(owner, reset: reset)
            if !alreadyFinished, absence != .unadmitted {
                XCTAssertThrowsError(try reopened.finish(reset))
                XCTAssertThrowsError(try reopened.finish(reset, runInventory: present))
                XCTAssertFalse(try XCTUnwrap(reopened.status()).completed)
            }
            try reopened.finish(reset, runInventory: absent)
            if let removal {
                let durable = ClusterWorkerResetRepository(store: SQLiteStateStore(configuration: store.configuration))
                let proof = try XCTUnwrap(durable.runRemovalProof(for: removal))
                XCTAssertEqual(proof.runs.count, 1)
                XCTAssertEqual(proof.runs.first?.reference, .init(projectUUID: intent.assignment.projectUUID,
                    operationUUID: intent.operationUUID, confirmationSHA256: intent.confirmationSHA256,
                    nativeScope: .init(projectName: intent.projectName, serviceName: intent.serviceName, capabilitySHA256: intent.capabilitySHA256,
                        dispatchDeadlineMilliseconds: intent.dispatchDeadlineMilliseconds)))
                XCTAssertEqual(proof.runs.first?.receipt.absenceSHA256, absent.semanticSHA256)
                XCTAssertEqual(proof.runs.first?.receipt.succeeded, alreadyFinished || lostStartReply)
                XCTAssertTrue(try durable.stageRemoval(removal).completed)
            } else {
                XCTAssertTrue(try reopened.stageOffline(confirmation: digest).completed)
            }
            try store.withValidatedConnection(readOnly: true) { connection in
                let rows = try connection.query("SELECT terminal_status FROM cluster_ephemeral_runs WHERE operation_uuid = ?",
                    bindings: [.text(intent.operationUUID.uuidString.lowercased())])
                XCTAssertEqual(rows, absence == .unadmitted ? [] : [[alreadyFinished || lostStartReply ? "executed" : "failed"]])
            }
        }
    }

    func testWorkerRunExpiredBeforeCreateReturnsVerifiedAbsence() throws {
        try withTemporaryStore { store, _ in
            let (intent, assignment, authority) = try prepareWorkerRun(store, member: AssignmentMember())
            let expired = Date(timeIntervalSince1970: Double(intent.dispatchDeadlineMilliseconds + 1_000) / 1_000)
            let journal = ClusterWorkerRunJournal(store: store)
            XCTAssertEqual(try journal.admit(intent, assignment: assignment, authority: .worker(authority), requireLink: {}, now: expired), .admitted)
            let empty = try runInventory(intent)
            XCTAssertFalse(try journal.claimCreate(intent, assignment: assignment, authority: .worker(authority),
                inventory: empty, requireLink: {}, now: expired))
            let phase = try journal.observe(intent, assignment: assignment, authority: .worker(authority), inventory: empty, requireLink: {}, now: expired)
            guard case .finished(let receipt) = phase else { return XCTFail("An unopened expired Run should finish with verified absence.") }
            XCTAssertNil(receipt.exit)
            XCTAssertFalse(receipt.succeeded)
            XCTAssertEqual(receipt.absenceSHA256, empty.semanticSHA256)
            let reopened = ClusterWorkerRunJournal(store: SQLiteStateStore(configuration: store.configuration))
            XCTAssertEqual(try reopened.admit(intent, assignment: assignment, authority: .worker(authority), requireLink: {}, now: expired), phase)
        }
    }

    func testWorkerServiceDenialsKeepOnlyVerifiedOperationsOnCurrentLinks() throws {
        try withTemporaryStore { store, _ in
            enum LinkError: Error { case retired }
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            let assignment = try member.assignment(project: UUID(), generation: 1)
            let operation = UUID()
            let untrustedOperation = UUID()
            _ = try journal.accept(assignment.binding, inputs: assignment.inputs, operationUUID: operation, authority: authority)

            try journal.recordServiceStreamDenial(binding: assignment.binding, operation: operation, authority: authority,
                                                  requireLiveSession: {})
            try journal.recordServiceStreamDenial(binding: assignment.binding, operation: untrustedOperation, authority: authority,
                                                  requireLiveSession: {})
            var checks = 0
            XCTAssertThrowsError(try journal.recordServiceStreamDenial(
                binding: assignment.binding, operation: operation, authority: authority
            ) {
                checks += 1
                if checks == 2 { throw LinkError.retired }
            })
            XCTAssertEqual(checks, 2)

            let reopened = SQLiteStateStore(configuration: store.configuration)
            let denials = try reopened.events.loadAll().filter { $0.type == ClusterEventKind.serviceStreamDenied.rawValue }
            let payloads = denials.compactMap(ClusterEventPayload.decode)
            XCTAssertEqual(payloads.count, 2)
            XCTAssertEqual(Set(payloads.map(\.nodeUUID)), [authority.nodeUUID])
            XCTAssertEqual(payloads.filter { $0.clusterOperationUUID == operation }.count, 1)
            XCTAssertFalse(payloads.contains { $0.clusterOperationUUID == untrustedOperation })
        }
    }

    func testWorkerSecretBindingJournalFencesInstallAndResumesExactRevocation() throws {
        enum Interrupted: Error { case handoff, deletion }
        try withTemporaryStore { store, database in
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let project = UUID()
            let workload = UUID()
            let offered = try member.assignment(project: project, generation: 1)
            let journal = ClusterWorkerAssignmentJournal(store: store)
            _ = try journal.accept(offered.binding, inputs: offered.inputs, operationUUID: UUID(), authority: authority)
            let current = try XCTUnwrap(journal.current(project: project))
            let scope = try ClusterSecretBindingScope(
                assignmentUUID: offered.binding.assignmentUUID, projectUUID: project, nodeUUID: member.worker,
                workloadUUID: workload, generation: 1, serviceName: "api", name: "TOKEN"
            )
            let otherGeneration = try ClusterSecretBindingScope(
                assignmentUUID: offered.binding.assignmentUUID, projectUUID: project, nodeUUID: member.worker,
                workloadUUID: workload, generation: 2, serviceName: "api", name: "TOKEN"
            )
            let repository = ClusterSecretBindingRepository(store: store)
            let live = {}
            XCTAssertThrowsError(try repository.reserve(scope, for: current, authority: authority, requireLiveSession: {
                throw Interrupted.handoff
            }))
            XCTAssertNil(try repository.phase(scope, for: current))
            XCTAssertEqual(try repository.reserve(scope, for: current, authority: authority, requireLiveSession: live), .reserved)
            XCTAssertEqual(try repository.reserve(otherGeneration, for: current, authority: authority, requireLiveSession: live), .reserved)
            var checks = 0
            XCTAssertThrowsError(try repository.markInstalled(scope, for: current, authority: authority, requireLiveSession: {
                checks += 1
                if checks == 2 { throw Interrupted.handoff }
            }))
            XCTAssertEqual(try repository.phase(scope, for: current), .reserved)
            XCTAssertEqual(try store.events.loadAll().map(\.type), [ClusterEventKind.assignmentAccepted.rawValue])
            for _ in 0..<2 {
                try repository.markInstalled(scope, for: current, authority: authority, requireLiveSession: live)
            }
            XCTAssertEqual(try repository.phase(scope, for: current), .installed)
            XCTAssertThrowsError(try repository.revokeEndedGeneration(
                workload: workload, generation: 1, service: "api", for: current, requireAuthority: live
            ) { item in
                XCTAssertEqual(item, scope.bindingUUID)
                throw Interrupted.deletion
            })
            let reopened = ClusterSecretBindingRepository(store: SQLiteStateStore(path: database.path))
            XCTAssertEqual(try reopened.phase(scope, for: current), .revoking)
            XCTAssertThrowsError(try reopened.reserve(scope, for: current, authority: authority, requireLiveSession: live)) {
                XCTAssertEqual($0 as? ClusterSecretBindingError, .revoked)
            }

            var deleted: [UUID] = []
            for _ in 0..<2 {
                try reopened.revokeEndedGeneration(
                    workload: workload, generation: 1, service: "api", for: current, requireAuthority: live
                ) { deleted.append($0) }
            }
            XCTAssertEqual(deleted, [scope.bindingUUID])
            XCTAssertEqual(try reopened.phase(scope, for: current), .revoked)
            XCTAssertEqual(try reopened.phase(otherGeneration, for: current), .reserved)
            let successorOffer = try member.assignment(project: project, generation: 2)
            _ = try journal.accept(successorOffer.binding, inputs: successorOffer.inputs, operationUUID: UUID(), authority: authority)
            let successor = try XCTUnwrap(journal.current(project: project))
            XCTAssertThrowsError(try reopened.markInstalled(otherGeneration, for: current, authority: authority, requireLiveSession: live))
            try reopened.revokeEndedAssignment(current, replacingWith: successor, requireAuthority: live) { deleted.append($0) }
            XCTAssertEqual(deleted, [scope.bindingUUID, otherGeneration.bindingUUID])
            let types = try store.events.loadAll().map(\.type)
            XCTAssertEqual(types.filter { $0 == ClusterEventKind.secretDelivered.rawValue }.count, 1)
            XCTAssertEqual(types.filter { $0 == ClusterEventKind.secretRevoked.rawValue }.count, 2)
        }
    }

    func testDownAfterScaleDownRevokesRetainedSecretsFromTheirHistoricalAssignment() throws {
        enum LostReply: Error { case deletion }
        try withTemporaryStore { store, database in
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let project = UUID()
            let original = try ClusterAssignmentRecoveryInputs(canonicalManifest: "project: demo\nreplicas: 2",
                canonicalPlacementMapJSON: """
                    {"projectUUID":"\(project.uuidString)","replicas":[
                    {"nodeUUID":"\(member.worker.uuidString)","serviceName":"api","replicaIndex":0,"epoch":1},
                    {"nodeUUID":"\(member.worker.uuidString)","serviceName":"api","replicaIndex":1,"epoch":1}]}
                    """)
            let retained = try member.assignment(project: project, generation: 2).inputs
            func binding(_ inputs: ClusterAssignmentRecoveryInputs, generation: Int64, digest: Character) throws -> ClusterAssignmentBinding {
                try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: generation,
                    fencingToken: UUID(), inputs: inputs).confirmed(nodePlanSHA256: String(repeating: digest, count: 64))
            }
            let journal = ClusterWorkerAssignmentJournal(store: store)
            let initial = try binding(original, generation: 1, digest: "a")
            let initialOperation = UUID()
            _ = try journal.accept(initial, inputs: original, operationUUID: initialOperation, authority: authority)
            let initialAssignment = try XCTUnwrap(journal.current(project: project))
            let scope = try ClusterSecretBindingScope(assignmentUUID: initial.assignmentUUID, projectUUID: project, nodeUUID: member.worker,
                workloadUUID: UUID(), generation: 1, serviceName: "api", name: "TOKEN")
            let secrets = ClusterSecretBindingRepository(store: store)
            _ = try secrets.reserve(scope, for: initialAssignment, authority: authority, requireLiveSession: {})
            try secrets.markInstalled(scope, for: initialAssignment, authority: authority, requireLiveSession: {})
            let timestamp = ISO8601DateFormatter().string(from: Date())
            func intent(_ command: String, _ binding: ClusterAssignmentBinding, _ operation: UUID) -> OperationGroupRecord {
                .init(id: UUID().uuidString.lowercased(), operationID: operation.uuidString.lowercased(), groupKind: "lifecycle-v1",
                    projectID: "project-demo", serviceName: nil, plannedActionType: command, status: .interrupted,
                    groupIdempotencyKey: binding.nodePlanSHA256, planHash: binding.nodePlanSHA256, checkpoint: "intent-persisted",
                    lockOwner: nil, lockExpiresAt: nil, rollbackAvailable: false, manualRecoveryHintRedacted: "", createdAt: timestamp,
                    updatedAt: timestamp, metadataJSONRedacted: "{}", fencingToken: binding.fencingToken.uuidString.lowercased(),
                    intentJSONRedacted: "{}")
            }
            func finish(_ intent: OperationGroupRecord) throws {
                _ = try store.operationGroups.resumeInterrupted(groupID: intent.id, expectedFencingToken: intent.fencingToken,
                    lockOwner: "secret-lineage-test", lockExpiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)),
                    updatedAt: timestamp)
                try store.operationGroups.finish(groupID: intent.id, status: .succeeded, checkpoint: "verified", manualRecoveryHintRedacted: "",
                    updatedAt: timestamp, metadataJSONRedacted: "{}")
            }
            let scaleDown = try binding(retained, generation: 2, digest: "b")
            let scaleDownOperation = UUID()
            let scaleDownIntent = intent("stop", scaleDown, scaleDownOperation)
            _ = try journal.acceptSupersededStop(scaleDown, replacing: initial, previousOperation: initialOperation, inputs: retained,
                operationUUID: scaleDownOperation, authority: authority, intent: scaleDownIntent, retiresLocalPlacements: true, requireLiveSession: {})
            try finish(scaleDownIntent)

            let down = try binding(retained, generation: 3, digest: "c")
            let downOperation = UUID()
            let downIntent = intent("down", down, downOperation)
            _ = try journal.acceptDown(down, replacing: scaleDown, previousOperation: scaleDownOperation, inputs: retained,
                operationUUID: downOperation, authority: authority, intent: downIntent, requireLiveSession: {})
            let current = try XCTUnwrap(journal.current(project: project))
            func revoke(_ repository: ClusterSecretBindingRepository, remove: (UUID) throws -> Void) throws {
                try repository.revokeCompletedTeardown(predecessor: scaleDown, previousOperation: scaleDownOperation,
                    successor: current, authority: authority, kind: .down, requireLiveSession: {}, remove: remove)
            }
            XCTAssertThrowsError(try revoke(secrets) { _ in XCTFail("Unverified Down released a retained secret.") })
            try finish(downIntent)
            XCTAssertThrowsError(try revoke(secrets) { item in
                XCTAssertEqual(item, scope.bindingUUID)
                throw LostReply.deletion
            }) { XCTAssertEqual($0 as? LostReply, .deletion) }
            let reopened = ClusterSecretBindingRepository(store: SQLiteStateStore(path: database.path))
            var removed: [UUID] = []
            for _ in 0..<2 { try revoke(reopened) { removed.append($0) } }
            XCTAssertEqual(removed, [scope.bindingUUID])
            let events = try store.events.loadAll()
            let revoked = events.filter { $0.type == ClusterEventKind.secretRevoked.rawValue }
            XCTAssertEqual(revoked.count, 1)
            XCTAssertEqual(revoked.compactMap(ClusterEventPayload.decode).first?.clusterOperationUUID, downOperation)
        }
    }

    func testWorkerResetResumesExactSecretDeletionBeforeCompleting() throws {
        try withTemporaryStore { store, database in
            let member = AssignmentMember(caDER: Data("abc".utf8))
            try member.install(in: store)
            let owner = UUID()
            try store.withValidatedConnection { connection in
                try connection.run("""
                    UPDATE cluster_membership
                    SET credential_owner_uuid = ?, server_certificate_sha256 = ?, client_certificate_sha256 = ?, ca_der_base64 = ?
                    """, bindings: [.text(owner.uuidString.lowercased()), .text(String(repeating: "a", count: 64)),
                                   .text(String(repeating: "b", count: 64)), .text("YWJj")])
                try connection.run("INSERT INTO cluster_worker_credential_owners VALUES (?, ?, ?, 1)", bindings: [
                    .text(owner.uuidString.lowercased()), .text(member.cluster.uuidString.lowercased()),
                    .text(member.worker.uuidString.lowercased())
                ])
            }
            let authority = try member.authority()
            let project = UUID()
            let assignment = try member.assignment(project: project, generation: 1)
            let journal = ClusterWorkerAssignmentJournal(store: store)
            _ = try journal.accept(assignment.binding, inputs: assignment.inputs, operationUUID: UUID(), authority: authority)
            let current = try XCTUnwrap(journal.current(project: project))
            let scope = try ClusterSecretBindingScope(
                assignmentUUID: assignment.binding.assignmentUUID, projectUUID: project, nodeUUID: member.worker,
                workloadUUID: UUID(), generation: 1, serviceName: "api", name: "TOKEN"
            )
            _ = try ClusterSecretBindingRepository(store: store).reserve(scope, for: current, authority: authority, requireLiveSession: {})
            let repository = ClusterWorkerResetRepository(store: store)
            let plan = try repository.preview()
            XCTAssertThrowsError(try repository.stageOffline(confirmation: String(repeating: "b", count: 64)))
            XCTAssertNil(try repository.status())
            let reset = try repository.stageOffline(confirmation: plan.sha256())
            XCTAssertFalse(reset.completed)
            XCTAssertNil(try journal.current(project: project))
            XCTAssertThrowsError(try repository.finish(reset))
            XCTAssertThrowsError(try repository.recordSecretRemoval(scope, reset: reset))
            XCTAssertEqual(try repository.prepareSecretRemoval(for: reset), scope)

            let reopened = ClusterWorkerResetRepository(store: SQLiteStateStore(path: database.path))
            XCTAssertEqual(try reopened.status(), reset)
            XCTAssertEqual(try reopened.prepareSecretRemoval(for: reset), scope)
            try reopened.recordSecretRemoval(scope, reset: reset)
            XCTAssertNil(try reopened.prepareSecretRemoval(for: reset))
            XCTAssertThrowsError(try reopened.recordSecretRemoval(scope, reset: reset))
            XCTAssertThrowsError(try reopened.finish(reset))
            try reopened.recordCredentialRemoval(try XCTUnwrap(reopened.credentialOwners(for: reset).first), reset: reset)
            try reopened.finish(reset)
            XCTAssertEqual(try reopened.status()?.completed, true)
            XCTAssertEqual(try store.events.loadAll().map(\.type),
                           [ClusterEventKind.assignmentAccepted.rawValue, ClusterEventKind.secretRevoked.rawValue, "cluster.node.reset"])
        }
    }

    func testControlRecordsSecretDeliveryOnceForTheExactBinding() throws {
        try withTemporaryStore { store, _ in
            try store.migrate()
            let binding = try ClusterSecretBindingScope(
                assignmentUUID: UUID(), projectUUID: UUID(), nodeUUID: UUID(), workloadUUID: UUID(),
                generation: 1, serviceName: "api", name: "TOKEN"
            )
            let operation = UUID()
            try store.events.recordClusterSecretDelivered(operation: operation, binding: binding)
            try store.events.recordClusterSecretDelivered(operation: operation, binding: binding)
            let events = try store.events.loadAll()
            XCTAssertEqual(events.count, 1)
            let event = try XCTUnwrap(events.first)
            XCTAssertEqual(event.type, ClusterEventKind.secretDelivered.rawValue)
            let payload = try XCTUnwrap(ClusterEventPayload.decode(event))
            XCTAssertEqual(payload.clusterOperationUUID, operation)
            XCTAssertEqual(payload.nodeUUID, binding.nodeUUID)
            XCTAssertEqual(payload.name, "TOKEN")
        }
    }


    func testWorkerExecuteFenceInvokesOnlyTheExactCurrentOperation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-assignment-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("state.sqlite").path)
        let member = AssignmentMember()
        try member.install(in: store)
        let authority = try member.authority()
        let assignment = try member.assignment(project: UUID(), generation: 1)
        let operation = UUID()
        let journal = ClusterWorkerAssignmentJournal(store: store)
        XCTAssertEqual(try journal.accept(
            assignment.binding, inputs: assignment.inputs, operationUUID: operation, authority: authority
        ), .accepted)
        let returned = try await journal.withCurrent(assignment.binding, operationUUID: operation, authority: authority) {
            $0.binding
        }
        XCTAssertEqual(returned, assignment.binding)
        do {
            try await journal.withCurrent(assignment.binding, operationUUID: UUID(), authority: authority) { _ in
                XCTFail("An unconfirmed operation must never reach the executor")
            }
            XCTFail("A mismatched operation must fail")
        } catch {
            XCTAssertEqual(error as? ClusterAssignmentStateError, .staleAssignment)
        }
    }

    func testWorkerReconciliationEnumeratesOnlyCurrentProjectsAndFencesSupersededIntent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hostwright-reconcile-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteStateStore(path: directory.appendingPathComponent("state.sqlite").path)
        try store.migrate()
        let former = AssignmentMember()
        let member = AssignmentMember()
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let pageSize = ClusterWorkerAssignmentJournal.maximumProjectPageSize
        let projects = try (0...pageSize + 1).map { index in
            try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-" + String(format: "%012x", index)))
        }
        XCTAssertEqual(try journal.currentProjects(), [])
        try former.install(in: store)
        let historical = try former.assignment(project: projects[0], generation: 42)
        XCTAssertEqual(try journal.accept(
            historical.binding, inputs: historical.inputs, operationUUID: UUID(), authority: former.authority()
        ), .accepted)

        try member.install(in: store)
        let authority = try member.authority()
        for project in projects.dropFirst() {
            let assignment = try member.assignment(project: project, generation: 1)
            XCTAssertEqual(try journal.accept(
                assignment.binding, inputs: assignment.inputs, operationUUID: UUID(), authority: authority
            ), .accepted)
        }
        let reopened = ClusterWorkerAssignmentJournal(store: SQLiteStateStore(configuration: store.configuration))
        let firstPage = Array(projects[1...pageSize])
        let finalProject = try XCTUnwrap(projects.last)
        XCTAssertEqual(try reopened.currentProjects(), firstPage)
        XCTAssertEqual(try reopened.currentProjects(after: projects[pageSize]), [finalProject])
        XCTAssertEqual(try reopened.currentProjects(after: finalProject), [])

        let first = try XCTUnwrap(reopened.current(project: projects[1]))
        let retained = try await reopened.withPersistedCurrent(first) { $0.binding }
        XCTAssertEqual(retained, first.binding)
        let successor = try member.assignment(project: projects[1], generation: 2)
        XCTAssertEqual(try journal.accept(
            successor.binding, inputs: successor.inputs, operationUUID: UUID(), authority: authority
        ), .accepted)
        XCTAssertEqual(try reopened.currentProjects(), firstPage)
        do {
            try await reopened.withPersistedCurrent(first) { _ in
                XCTFail("A superseded assignment reached the reconciler")
            }
            XCTFail("Recovery must refuse a superseded assignment")
        } catch {
            XCTAssertEqual(error as? ClusterAssignmentStateError, .staleAssignment)
        }
    }

    func testWorkerRecoveryContinuesPastASupersededPageBoundaryAfterReopen() throws {
        try withTemporaryStore { store, _ in
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            let pageSize = ClusterWorkerAssignmentJournal.maximumProjectPageSize
            let projects = try (1...(pageSize + 2)).map { number in
                try XCTUnwrap(UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number)))
            }
            let bindings = try projects.map { project in
                let assignment = try member.assignment(project: project, generation: 1)
                XCTAssertEqual(try journal.accept(
                    assignment.binding, inputs: assignment.inputs, operationUUID: UUID(), authority: authority
                ), .accepted)
                return assignment.binding
            }
            let firstPage = try journal.currentProjects()
            XCTAssertEqual(firstPage, Array(projects.prefix(pageSize)))
            let cursor = try XCTUnwrap(firstPage.last)

            for project in [cursor, projects[pageSize]] {
                let assignment = try member.assignment(project: project, generation: 2)
                XCTAssertEqual(try journal.accept(
                    assignment.binding, inputs: assignment.inputs, operationUUID: UUID(), authority: authority
                ), .accepted)
            }

            let reopened = ClusterWorkerAssignmentJournal(store: SQLiteStateStore(configuration: store.configuration))
            let secondPage = try reopened.currentProjects(after: cursor)
            XCTAssertEqual(secondPage, Array(projects.dropFirst(pageSize)))
            XCTAssertEqual(Set(firstPage + secondPage).count, projects.count)
            XCTAssertTrue(try reopened.currentProjects(after: XCTUnwrap(secondPage.last)).isEmpty)
            XCTAssertEqual(try reopened.current(project: cursor)?.binding.generation, 2)
            XCTAssertEqual(try reopened.current(project: projects[pageSize])?.binding.generation, 2)
            let last = try XCTUnwrap(bindings.last)
            XCTAssertEqual(try reopened.current(project: last.projectUUID)?.binding, last)
        }
    }

    func testWorkerAssignmentJournalFencesGenerationAndExactReplayAcrossReopen() throws {
        try withTemporaryStore { store, database in
            let scope = AssignmentMember()
            try scope.install(in: store)
            let authority = try scope.authority()
            let project = UUID()
            let first = try scope.assignment(project: project, generation: 1)
            let operation = UUID()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            XCTAssertEqual(try journal.accept(first.binding, inputs: first.inputs, operationUUID: operation, authority: authority), .accepted)

            let reopened = ClusterWorkerAssignmentJournal(store: SQLiteStateStore(path: database.path))
            XCTAssertEqual(try reopened.accept(first.binding, inputs: first.inputs, operationUUID: operation, authority: authority), .replayed)
            XCTAssertThrowsError(try reopened.accept(first.binding, inputs: first.inputs, operationUUID: UUID(), authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            let competing = try scope.assignment(project: project, generation: 1)
            XCTAssertThrowsError(try reopened.accept(competing.binding, inputs: competing.inputs, operationUUID: operation, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            let successor = try scope.assignment(project: project, generation: 2)
            XCTAssertThrowsError(try reopened.accept(successor.binding, inputs: successor.inputs, operationUUID: operation, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            XCTAssertEqual(try reopened.current(project: project)?.binding, first.binding)
            let successorOperation = UUID()
            XCTAssertEqual(try reopened.accept(
                successor.binding, inputs: successor.inputs, operationUUID: successorOperation, authority: authority
            ), .accepted)
            let third = try scope.assignment(project: project, generation: 3)
            XCTAssertThrowsError(try reopened.accept(third.binding, inputs: third.inputs, operationUUID: operation, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            XCTAssertThrowsError(try reopened.accept(first.binding, inputs: first.inputs, operationUUID: operation, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertEqual(try reopened.current(project: project)?.binding, successor.binding)

            let events = try SQLiteStateStore(path: database.path).events.streamPage(after: nil).events
            XCTAssertEqual(events.map(\.event.type), Array(repeating: ClusterEventKind.assignmentAccepted.rawValue, count: 2))
            let records = try events.map { try XCTUnwrap(ClusterEventPayload.decode($0.event)) }
            XCTAssertEqual(records.map(\.clusterOperationUUID), [operation, successorOperation])
            XCTAssertEqual(records.map(\.nodeUUID), [scope.worker, scope.worker])
        }
    }

    func testAssignmentCommitRollsBackFenceAndAcceptanceEventWhenHandoffCloses() throws {
        enum Closed: Error { case handoff }
        try withTemporaryStore { store, database in
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let project = UUID()
            let first = try member.assignment(project: project, generation: 1)
            let next = try member.assignment(project: project, generation: 2)
            let operation = UUID()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            XCTAssertEqual(try journal.accept(first.binding, inputs: first.inputs, operationUUID: UUID(), authority: authority), .accepted)
            let acceptedEvents = try store.events.loadAll()

            XCTAssertThrowsError(try journal.accept(
                next.binding, inputs: next.inputs, operationUUID: operation, authority: authority,
                requireLiveSession: {
                    XCTAssertEqual(try journal.current(project: project)?.binding, first.binding)
                    throw Closed.handoff
                }
            )) { XCTAssertEqual($0 as? Closed, .handoff) }
            let reopened = ClusterWorkerAssignmentJournal(store: SQLiteStateStore(path: database.path))
            XCTAssertEqual(try reopened.current(project: project)?.binding, first.binding)
            XCTAssertEqual(try store.events.loadAll(), acceptedEvents)

            XCTAssertEqual(try reopened.accept(next.binding, inputs: next.inputs, operationUUID: operation, authority: authority), .accepted)
            let committedEvents = try store.events.loadAll()
            XCTAssertEqual(committedEvents.count, acceptedEvents.count + 1)
            XCTAssertThrowsError(try reopened.accept(
                next.binding, inputs: next.inputs, operationUUID: operation, authority: authority,
                requireLiveSession: { throw Closed.handoff }
            )) { XCTAssertEqual($0 as? Closed, .handoff) }
            XCTAssertEqual(try reopened.accept(next.binding, inputs: next.inputs, operationUUID: operation, authority: authority), .replayed)
            XCTAssertEqual(try store.events.loadAll(), committedEvents)

            let newProject = UUID()
            let uncommitted = try member.assignment(project: newProject, generation: 1)
            let newOperation = UUID()
            XCTAssertThrowsError(try reopened.accept(
                uncommitted.binding, inputs: uncommitted.inputs, operationUUID: newOperation, authority: authority,
                requireLiveSession: {
                    XCTAssertEqual(try journal.currentProjects(), [project])
                    throw Closed.handoff
                }
            )) { XCTAssertEqual($0 as? Closed, .handoff) }
            XCTAssertEqual(try journal.currentProjects(), [project])
            XCTAssertNil(try journal.current(project: newProject))
            XCTAssertEqual(try store.events.loadAll(), committedEvents)

            XCTAssertEqual(try reopened.accept(
                uncommitted.binding, inputs: uncommitted.inputs, operationUUID: newOperation, authority: authority
            ), .accepted)
            XCTAssertEqual(Set(try journal.currentProjects()), [project, newProject])
            XCTAssertEqual(try journal.current(project: newProject)?.clusterOperationUUID, newOperation)
            XCTAssertEqual(try store.events.loadAll().count, committedEvents.count + 1)
        }
    }

    func testDownAssignmentPersistsExactPredecessorAndIntentAcrossReopen() throws {
        enum Closed: Error { case handoff }
        try withTemporaryStore { store, database in
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let project = UUID()
            let before = try member.assignment(project: project, generation: 1)
            let offered = try member.assignment(project: project, generation: 2)
            let down = try ClusterAssignmentBinding(
                assignmentUUID: offered.binding.assignmentUUID, projectUUID: project, generation: 2,
                fencingToken: offered.binding.fencingToken, manifestSHA256: before.binding.manifestSHA256,
                placementMapSHA256: before.binding.placementMapSHA256, nodePlanSHA256: String(repeating: "b", count: 64)
            )
            let upOperation = UUID()
            let downOperation = UUID()
            let id = UUID().uuidString.lowercased()
            let now = "2026-12-06T01:00:00Z"
            func intent(_ command: String, json: String = "{}") -> OperationGroupRecord {
                OperationGroupRecord(
                    id: id, operationID: downOperation.uuidString.lowercased(), groupKind: "lifecycle-v1", projectID: "project-demo",
                    serviceName: nil, plannedActionType: command, status: .interrupted, groupIdempotencyKey: down.nodePlanSHA256,
                    planHash: down.nodePlanSHA256, checkpoint: "intent-persisted", lockOwner: nil, lockExpiresAt: nil,
                    rollbackAvailable: false, manualRecoveryHintRedacted: "", createdAt: now, updatedAt: now,
                    metadataJSONRedacted: "{}", fencingToken: down.fencingToken.uuidString.lowercased(), intentJSONRedacted: json
                )
            }
            let journal = ClusterWorkerAssignmentJournal(store: store)
            XCTAssertEqual(try journal.accept(before.binding, inputs: before.inputs, operationUUID: upOperation, authority: authority), .accepted)
            let beforeEvents = try store.events.loadAll()
            func accept(_ journal: ClusterWorkerAssignmentJournal, priorOperation: UUID, plan: OperationGroupRecord,
                        requireLiveSession: () throws -> Void = {}) throws -> ClusterWorkerAssignmentJournal.Admission {
                try journal.acceptDown(down, replacing: before.binding, previousOperation: priorOperation,
                                       inputs: before.inputs, operationUUID: downOperation, authority: authority,
                                       intent: plan, requireLiveSession: requireLiveSession)
            }
            XCTAssertThrowsError(try accept(journal, priorOperation: UUID(), plan: intent("down"))) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertThrowsError(try accept(journal, priorOperation: upOperation, plan: intent("up"))) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding)
            }
            XCTAssertThrowsError(try accept(journal, priorOperation: upOperation, plan: intent("down"), requireLiveSession: {
                throw Closed.handoff
            })) { XCTAssertEqual($0 as? Closed, .handoff) }
            let reopenedStore = try SQLiteStateStore(path: database.path)
            let reopenedJournal = ClusterWorkerAssignmentJournal(store: reopenedStore)
            XCTAssertEqual(try reopenedJournal.current(project: project)?.binding, before.binding)
            XCTAssertNil(try reopenedStore.operationGroups.latest(groupIdempotencyKey: down.nodePlanSHA256))
            XCTAssertEqual(try reopenedStore.events.loadAll(), beforeEvents)

            XCTAssertEqual(try accept(reopenedJournal, priorOperation: upOperation, plan: intent("down")), .accepted)
            XCTAssertEqual(try reopenedJournal.current(project: project)?.binding, down)
            XCTAssertEqual(try reopenedStore.operationGroups.latest(groupIdempotencyKey: down.nodePlanSHA256), intent("down"))
            let generation = try XCTUnwrap(reopenedJournal.acceptedGeneration(project: project, authority: authority))
            XCTAssertTrue(generation.matches(down, operationUUID: downOperation))
            XCTAssertFalse(generation.matches(before.binding, operationUUID: upOperation))
            XCTAssertEqual(generation.recoveryGroupUUID, UUID(uuidString: id))
            let resumedJournal = ClusterWorkerAssignmentJournal(store: try SQLiteStateStore(path: database.path))
            XCTAssertEqual(try accept(resumedJournal, priorOperation: upOperation, plan: intent("down")), .replayed)
            let successor = try XCTUnwrap(resumedJournal.current(project: project))
            let predecessor = try resumedJournal.predecessorForDown(
                before.binding, operationUUID: upOperation, successor: successor, authority: authority
            )
            XCTAssertEqual(predecessor.binding, before.binding)
            XCTAssertThrowsError(try accept(resumedJournal, priorOperation: upOperation, plan: intent("down", json: "{\"changed\":true}"))) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            XCTAssertEqual(try reopenedStore.events.loadAll().count, beforeEvents.count + 1)

            let removal = try ClusterAssignmentOffer(assignmentUUID: UUID(), projectUUID: project, generation: 3,
                fencingToken: UUID(), inputs: before.inputs).confirmed(nodePlanSHA256: String(repeating: "c", count: 64))
            let rmOperation = UUID()
            let rmIntent = OperationGroupRecord(
                id: UUID().uuidString.lowercased(), operationID: rmOperation.uuidString.lowercased(), groupKind: "lifecycle-v1",
                projectID: "project-demo", serviceName: nil, plannedActionType: "rm", status: .interrupted,
                groupIdempotencyKey: removal.nodePlanSHA256, planHash: removal.nodePlanSHA256, checkpoint: "intent-persisted",
                lockOwner: nil, lockExpiresAt: nil, rollbackAvailable: false, manualRecoveryHintRedacted: "", createdAt: now,
                updatedAt: now, metadataJSONRedacted: "{}", fencingToken: removal.fencingToken.uuidString.lowercased(),
                intentJSONRedacted: "{}"
            )
            func remove(_ journal: ClusterWorkerAssignmentJournal, after operation: UUID = downOperation,
                        requireLiveSession: () throws -> Void = {}) throws -> ClusterWorkerAssignmentJournal.Admission {
                try journal.acceptRemoval(removal, replacing: down, downOperation: operation, inputs: before.inputs,
                    operationUUID: rmOperation, authority: authority, intent: rmIntent, requireLiveSession: requireLiveSession)
            }
            XCTAssertThrowsError(try reopenedJournal.requireCompletedDown(down, operation: downOperation, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertThrowsError(try remove(reopenedJournal)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertNil(try reopenedStore.operationGroups.latest(groupIdempotencyKey: removal.nodePlanSHA256))
            _ = try reopenedStore.operationGroups.resumeInterrupted(groupID: id, expectedFencingToken: down.fencingToken.uuidString.lowercased(),
                lockOwner: "worker-down-fixture", lockExpiresAt: "2026-12-06T01:05:00Z", updatedAt: now)
            try reopenedStore.operationGroups.finish(groupID: id, status: .succeeded, checkpoint: "verified",
                manualRecoveryHintRedacted: "", updatedAt: now, metadataJSONRedacted: "{}")
            try reopenedJournal.requireCompletedDown(down, operation: downOperation, authority: authority)
            XCTAssertThrowsError(try remove(reopenedJournal, after: upOperation)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertThrowsError(try remove(reopenedJournal, requireLiveSession: { throw Closed.handoff })) {
                XCTAssertEqual($0 as? Closed, .handoff)
            }
            XCTAssertNil(try reopenedStore.operationGroups.latest(groupIdempotencyKey: removal.nodePlanSHA256))
            XCTAssertEqual(try reopenedJournal.current(project: project)?.binding, down)
            XCTAssertEqual(try remove(reopenedJournal), .accepted)
            XCTAssertEqual(try remove(resumedJournal), .replayed)
            XCTAssertEqual(try reopenedJournal.current(project: project)?.binding, removal)
            XCTAssertEqual(try reopenedStore.operationGroups.latest(groupIdempotencyKey: removal.nodePlanSHA256), rmIntent)

            let newer = try member.assignment(project: project, generation: 4)
            XCTAssertEqual(try reopenedJournal.accept(newer.binding, inputs: newer.inputs, operationUUID: UUID(), authority: authority), .accepted)
            XCTAssertThrowsError(try accept(resumedJournal, priorOperation: upOperation, plan: intent("down"))) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertThrowsError(try resumedJournal.predecessorForDown(
                before.binding, operationUUID: upOperation, successor: successor, authority: authority
            )) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment) }
            let genericSuccessor = try XCTUnwrap(resumedJournal.current(project: project))
            XCTAssertThrowsError(try resumedJournal.predecessorForDown(
                removal, operationUUID: rmOperation, successor: genericSuccessor, authority: authority
            )) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment) }
        }
    }

    func testSupersededStopPersistsTheExactPredecessorAndRejectsOtherAdmissions() throws {
        enum Closed: Error { case handoff }

        try withTemporaryStore { store, database in
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let project = UUID()
            let before = try member.assignment(project: project, generation: 1)
            let newInputs = try ClusterAssignmentRecoveryInputs(
                canonicalManifest: before.inputs.canonicalManifest,
                canonicalPlacementMapJSON: before.inputs.canonicalPlacementMapJSON
                    .replacingOccurrences(of: member.worker.uuidString, with: member.control.uuidString)
                    .replacingOccurrences(of: #""epoch":1"#, with: #""epoch":2"#)
            )
            let upOperation = UUID()
            let stopOperation = UUID()
            let stop = try ClusterAssignmentBinding(
                assignmentUUID: UUID(), projectUUID: project, generation: 3, fencingToken: UUID(),
                manifestSHA256: newInputs.manifestSHA256, placementMapSHA256: newInputs.placementMapSHA256,
                nodePlanSHA256: String(repeating: "c", count: 64)
            )
            let groupID = UUID().uuidString.lowercased()
            func intent(_ json: String) -> OperationGroupRecord {
                OperationGroupRecord(
                    id: groupID, operationID: stopOperation.uuidString.lowercased(), groupKind: "lifecycle-v1", projectID: "project-demo",
                    serviceName: nil, plannedActionType: "stop", status: .interrupted, groupIdempotencyKey: stop.nodePlanSHA256,
                    planHash: stop.nodePlanSHA256, checkpoint: "intent-persisted", lockOwner: nil, lockExpiresAt: nil,
                    rollbackAvailable: false, manualRecoveryHintRedacted: "", createdAt: "2026-12-06T01:00:00Z",
                    updatedAt: "2026-12-06T01:00:00Z", metadataJSONRedacted: "{}", fencingToken: stop.fencingToken.uuidString.lowercased(),
                    intentJSONRedacted: json
                )
            }
            let journal = ClusterWorkerAssignmentJournal(store: store)
            XCTAssertEqual(try journal.accept(before.binding, inputs: before.inputs, operationUUID: upOperation, authority: authority), .accepted)
            let source = try XCTUnwrap(journal.current(project: project))
            let originalEvents = try store.events.loadAll()

            func accept(_ journal: ClusterWorkerAssignmentJournal, requested: ClusterAssignmentBinding = stop,
                        previousOperation: UUID = upOperation, json: String = "{}",
                        live: () throws -> Void = {}) throws -> ClusterWorkerAssignmentJournal.Admission {
                try journal.acceptSupersededStop(requested, replacing: before.binding, previousOperation: previousOperation,
                    inputs: newInputs, operationUUID: stopOperation, authority: authority, intent: intent(json), requireLiveSession: live)
            }

            let repeatedFence = try ClusterAssignmentBinding(
                assignmentUUID: stop.assignmentUUID, projectUUID: project, generation: stop.generation, fencingToken: before.binding.fencingToken,
                manifestSHA256: stop.manifestSHA256, placementMapSHA256: stop.placementMapSHA256, nodePlanSHA256: stop.nodePlanSHA256
            )
            XCTAssertThrowsError(try accept(journal, requested: repeatedFence)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidBinding)
            }
            XCTAssertThrowsError(try accept(journal, previousOperation: UUID())) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
            XCTAssertThrowsError(try accept(journal, live: { throw Closed.handoff })) { XCTAssertEqual($0 as? Closed, .handoff) }
            let reopenedStore = try SQLiteStateStore(path: database.path)
            let reopened = ClusterWorkerAssignmentJournal(store: reopenedStore)
            XCTAssertEqual(try reopened.current(project: project), source)
            XCTAssertNil(try reopenedStore.operationGroups.load(id: groupID))
            XCTAssertEqual(try reopenedStore.events.loadAll(), originalEvents)

            XCTAssertEqual(try accept(reopened), .accepted)
            let restarted = ClusterWorkerAssignmentJournal(store: try SQLiteStateStore(path: database.path))
            XCTAssertEqual(try accept(restarted), .replayed)
            let successor = try XCTUnwrap(restarted.current(project: project))
            XCTAssertEqual(successor.binding, stop)
            XCTAssertEqual(try restarted.predecessorForSupersededStop(successor: successor, authority: authority), source)
            XCTAssertEqual(try reopenedStore.operationGroups.load(id: groupID), intent("{}"))
            XCTAssertThrowsError(try accept(restarted, json: #"{"changed":true}"#)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            XCTAssertThrowsError(try restarted.accept(stop, inputs: newInputs, operationUUID: stopOperation, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            XCTAssertEqual(try reopenedStore.events.loadAll().count, originalEvents.count + 1)

            let newer = try member.assignment(project: project, generation: 4)
            XCTAssertEqual(try reopened.accept(newer.binding, inputs: newer.inputs, operationUUID: UUID(), authority: authority), .accepted)
            XCTAssertThrowsError(try restarted.predecessorForSupersededStop(successor: successor, authority: authority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
        }
    }

    func testWorkerAssignmentJournalStartsSameProjectAtNewAuthorityAndRefusesOldSession() throws {
        try withTemporaryStore { store, _ in
            let former = AssignmentMember()
            let replacement = AssignmentMember()
            let project = UUID()
            try former.install(in: store)
            let oldAuthority = try former.authority()
            let high = try former.assignment(project: project, generation: 41)
            let operation = UUID()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            XCTAssertEqual(try journal.accept(high.binding, inputs: high.inputs, operationUUID: operation, authority: oldAuthority), .accepted)

            try replacement.install(in: store)
            XCTAssertNil(try journal.current(project: project))
            XCTAssertThrowsError(try journal.accept(high.binding, inputs: high.inputs, operationUUID: operation, authority: oldAuthority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
            }
            let replacementAuthority = try replacement.authority()
            XCTAssertNil(try journal.acceptedGeneration(project: project, authority: replacementAuthority))
            XCTAssertThrowsError(try journal.acceptedGeneration(project: project, authority: oldAuthority)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
            }
            let first = try replacement.assignment(project: project, generation: 1)
            let firstOperation = UUID()
            XCTAssertEqual(try journal.accept(
                first.binding, inputs: first.inputs, operationUUID: firstOperation, authority: replacementAuthority
            ), .accepted)
            XCTAssertEqual(try journal.current(project: project)?.binding, first.binding)
            XCTAssertTrue(try journal.acceptedGeneration(project: project, authority: replacementAuthority)?
                .matches(first.binding, operationUUID: firstOperation) == true)
        }
    }

    func testWorkerAssignmentJournalRefusesOperationReuseForAnotherProjectAfterReopen() throws {
        try withTemporaryStore { store, _ in
            let member = AssignmentMember()
            try member.install(in: store)
            let authority = try member.authority()
            let original = try member.assignment(project: UUID(), generation: 1)
            let other = try member.assignment(project: UUID(), generation: 1)
            let operation = UUID()
            let journal = ClusterWorkerAssignmentJournal(store: store)
            XCTAssertEqual(try journal.accept(
                original.binding, inputs: original.inputs, operationUUID: operation, authority: authority
            ), .accepted)

            let reopenedStore = SQLiteStateStore(configuration: store.configuration)
            let reopened = ClusterWorkerAssignmentJournal(store: reopenedStore)
            let before = try reopenedStore.events.loadAll()
            let offer = try ClusterAssignmentOffer(
                assignmentUUID: other.binding.assignmentUUID, projectUUID: other.binding.projectUUID,
                generation: other.binding.generation, fencingToken: other.binding.fencingToken, inputs: other.inputs
            )
            XCTAssertThrowsError(try reopened.preview(offer, operationUUID: operation, authority: authority) { _ in
                XCTFail("Reusing another project's operation must not reach the planner")
            }) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay) }
            XCTAssertThrowsError(try reopened.accept(
                other.binding, inputs: other.inputs, operationUUID: operation, authority: authority
            )) { XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay) }
            XCTAssertNil(try reopened.current(project: other.binding.projectUUID))
            XCTAssertEqual(try reopenedStore.events.loadAll(), before)

            XCTAssertEqual(try reopened.accept(
                original.binding, inputs: original.inputs, operationUUID: operation, authority: authority
            ), .replayed)
            XCTAssertEqual(try reopenedStore.events.loadAll(), before)
            let distinctOperation = UUID()
            XCTAssertEqual(try reopened.preview(offer, operationUUID: distinctOperation, authority: authority) {
                $0.operationUUID
            }, distinctOperation)
            XCTAssertEqual(try reopened.accept(
                other.binding, inputs: other.inputs, operationUUID: distinctOperation, authority: authority
            ), .accepted)
        }
    }

    func testWorkerAssignmentJournalCurrentReadFencesOnlyTheActiveCluster() throws {
        try withTemporaryStore { store, _ in
            let former = AssignmentMember()
            let current = AssignmentMember()
            let project = UUID()
            let journal = ClusterWorkerAssignmentJournal(store: store)

            func removeRecoveryInputs(for binding: ClusterAssignmentBinding) throws {
                try store.withValidatedConnection { connection in
                    try connection.run(
                        "DELETE FROM cluster_assignment_recovery_inputs WHERE assignment_uuid = ?",
                        bindings: [.text(binding.assignmentUUID.uuidString.lowercased())]
                    )
                }
            }

            try former.install(in: store)
            let history = try former.assignment(project: project, generation: 41)
            XCTAssertEqual(try journal.accept(
                history.binding, inputs: history.inputs, operationUUID: UUID(), authority: former.authority()
            ), .accepted)
            try removeRecoveryInputs(for: history.binding)

            try current.install(in: store)
            let first = try current.assignment(project: project, generation: 1)
            XCTAssertEqual(try journal.accept(
                first.binding, inputs: first.inputs, operationUUID: UUID(), authority: current.authority()
            ), .accepted)
            let accepted = try XCTUnwrap(journal.current(project: project))
            XCTAssertEqual(accepted.binding, first.binding)

            let successor = try current.assignment(project: project, generation: 2)
            XCTAssertEqual(try journal.accept(
                successor.binding, inputs: successor.inputs, operationUUID: UUID(), authority: current.authority()
            ), .accepted)
            try removeRecoveryInputs(for: successor.binding)
            try store.withValidatedConnection(readOnly: true) { connection in
                XCTAssertThrowsError(try accepted.requireCurrent(on: connection)) {
                    XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
                }
            }
        }
    }

    func testWorkerAssignmentJournalRefusesExpiredSkewedAndForeignCredentials() throws {
        try withTemporaryStore { store, _ in
            let scope = AssignmentMember()
            try scope.install(in: store)
            let project = UUID()
            let candidate = try scope.assignment(project: project, generation: 1)
            let journal = ClusterWorkerAssignmentJournal(store: store)
            let foreign = try AssignmentMember().authority()
            let staleEpoch = try scope.authority(epoch: 2)
            let expired = try scope.authority(expiresAt: Date(timeIntervalSince1970: 0))
            for authority in [foreign, staleEpoch, expired] {
                XCTAssertThrowsError(try journal.accept(candidate.binding, inputs: candidate.inputs, operationUUID: UUID(), authority: authority)) {
                    XCTAssertEqual($0 as? ClusterAssignmentStateError, .invalidAuthority)
                }
            }
            let versionSkew = try scope.authority(release: "0.0.4")
            XCTAssertThrowsError(try journal.accept(candidate.binding, inputs: candidate.inputs, operationUUID: UUID(), authority: versionSkew)) {
                XCTAssertEqual($0 as? ClusterNodeSessionError, .versionSkew)
            }
            XCTAssertNil(try journal.current(project: project))
        }
    }
}

extension HostwrightStateTests {
    func testWorkerRunResumesExactExitAndCleanupAfterStoreReopen() throws {
        try withTemporaryStore { store, _ in
            let member = AssignmentMember()
            let (intent, assignment, authority) = try prepareWorkerRun(store, member: member)
            let journal = ClusterWorkerRunJournal(store: store)
            let empty = try runInventory(intent)
            XCTAssertEqual(try journal.admit(intent, assignment: assignment, authority: .worker(authority), requireLink: {}), .admitted)
            XCTAssertTrue(try journal.claimCreate(intent, assignment: assignment, authority: .worker(authority), inventory: empty, requireLink: {}))

            let reopened = ClusterWorkerRunJournal(store: SQLiteStateStore(configuration: store.configuration))
            XCTAssertFalse(try reopened.claimCreate(intent, assignment: assignment, authority: .worker(authority), inventory: empty, requireLink: {}))
            XCTAssertEqual(try reopened.observe(intent, assignment: assignment, authority: .worker(authority), inventory: empty, requireLink: {}), .creating)
            let instance = UUID()
            let created = try runInventory(intent, instance: instance)
            XCTAssertEqual(try reopened.observe(intent, assignment: assignment, authority: .worker(authority), inventory: created, requireLink: {}), .starting(instance))
            let intruder = try runInventory(intent, instance: UUID())
            XCTAssertThrowsError(try reopened.observe(intent, assignment: assignment, authority: .worker(authority), inventory: intruder, requireLink: {})) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            let exit = RuntimeInventoryInitExit(operationID: intent.operationUUID.uuidString.lowercased(), exitCode: 0)
            let exited = try runInventory(intent, instance: instance, exit: exit)
            let proof = RuntimeExitedInstance(runtimeInstanceID: instance.uuidString.lowercased(), initExit: exit)
            XCTAssertEqual(try reopened.observe(intent, assignment: assignment, authority: .worker(authority), inventory: exited, requireLink: {}),
                .removing(instance: instance, exit: proof))

            let afterLostDelete = ClusterWorkerRunJournal(store: SQLiteStateStore(configuration: store.configuration))
            let completed = try afterLostDelete.observe(intent, assignment: assignment, authority: .worker(authority), inventory: empty, requireLink: {})
            guard case .finished(let receipt) = completed else { return XCTFail("Verified absence did not finish the run.") }
            XCTAssertEqual(receipt.exit, proof)
            XCTAssertEqual(receipt.absenceSHA256, empty.semanticSHA256)
            XCTAssertEqual(try journal.admit(intent, assignment: assignment, authority: .worker(authority), requireLink: {}), completed)
            XCTAssertFalse(try journal.claimCreate(intent, assignment: assignment, authority: .worker(authority), inventory: empty, requireLink: {}))
        }
    }

    func testWorkerRunRequiresFencedNativeAbsenceToFinishAnExpiredCreateClaim() throws {
        try withTemporaryStore { store, _ in
            let (intent, assignment, authority) = try prepareWorkerRun(store, member: AssignmentMember())
            let journal = ClusterWorkerRunJournal(store: store)
            let empty = try runInventory(intent)
            let expired = Date(timeIntervalSince1970: Double(intent.dispatchDeadlineMilliseconds + 100) / 1_000)
            _ = try journal.admit(intent, assignment: assignment, authority: .worker(authority), requireLink: {})
            XCTAssertTrue(try journal.claimCreate(intent, assignment: assignment, authority: .worker(authority), inventory: empty, requireLink: {}))
            let reopened = ClusterWorkerRunJournal(store: SQLiteStateStore(configuration: store.configuration))
            XCTAssertEqual(try reopened.observe(intent, assignment: assignment, authority: .worker(authority),
                inventory: empty, requireLink: {}, now: expired), .creating)

            let ledgerID = "cluster-worker-run:\(intent.operationUUID.uuidString.lowercased())"
            let protectedRecord = try store.withValidatedConnection { connection in
                let saved = try XCTUnwrap(connection.query("SELECT payload_json_redacted FROM operation_ledger WHERE id = ?",
                    bindings: [.text(ledgerID)]).first?.first ?? nil)
                try connection.run("UPDATE operation_ledger SET payload_json_redacted = json_remove(payload_json_redacted, '$.deadlineProtectedCreate') WHERE id = ?",
                    bindings: [.text(ledgerID)])
                return saved
            }
            XCTAssertEqual(try reopened.observe(intent, assignment: assignment, authority: .worker(authority),
                inventory: empty, afterRunCreateDeadline: true, requireLink: {}, now: expired), .creating)
            try store.withValidatedConnection {
                try $0.run("UPDATE operation_ledger SET payload_json_redacted = ? WHERE id = ?", bindings: [.text(protectedRecord), .text(ledgerID)])
            }

            let completed = try reopened.observe(intent, assignment: assignment, authority: .worker(authority),
                inventory: empty, afterRunCreateDeadline: true, requireLink: {}, now: expired)
            guard case .finished(let receipt) = completed else { return XCTFail("Fenced absence should finish the expired claim.") }
            XCTAssertNil(receipt.exit)
            XCTAssertEqual(receipt.absenceSHA256, empty.semanticSHA256)
            XCTAssertEqual(try journal.admit(intent, assignment: assignment, authority: .worker(authority),
                requireLink: {}, now: expired), completed)
        }
    }

    func testWorkerRunRetiresTheExactFailedCreateAfterDispatchExpires() throws {
        try withTemporaryStore { store, _ in
            let member = AssignmentMember()
            let (intent, assignment, authority) = try prepareWorkerRun(store, member: member)
            let journal = ClusterWorkerRunJournal(store: store)
            let empty = try runInventory(intent)
            let instance = UUID()
            let failed = try runInventory(intent, instance: instance, lifecycle: .failed)
            _ = try journal.admit(intent, assignment: assignment, authority: .worker(authority), requireLink: {})
            XCTAssertTrue(try journal.claimCreate(intent, assignment: assignment, authority: .worker(authority), inventory: empty, requireLink: {}))
            XCTAssertEqual(try journal.observe(intent, assignment: assignment, authority: .worker(authority), inventory: failed, requireLink: {}), .creating)
            let expired = Date(timeIntervalSince1970: Double(intent.dispatchDeadlineMilliseconds + 100) / 1_000)
            let reopened = ClusterWorkerRunJournal(store: SQLiteStateStore(configuration: store.configuration))
            let pending = ClusterWorkerRunJournal.Phase.removing(instance: instance, exit: nil)
            XCTAssertEqual(try reopened.observe(intent, assignment: assignment, authority: .worker(authority),
                inventory: failed, requireLink: {}, now: expired), pending)
            let replaced = try runInventory(intent, instance: UUID(), lifecycle: .failed)
            XCTAssertThrowsError(try reopened.observe(intent, assignment: assignment, authority: .worker(authority),
                inventory: replaced, requireLink: {}, now: expired)) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .conflictingReplay)
            }
            XCTAssertEqual(try reopened.admit(intent, assignment: assignment, authority: .worker(authority),
                requireLink: {}, now: expired), pending)
            let phase = try reopened.observe(intent, assignment: assignment, authority: .worker(authority),
                inventory: empty, requireLink: {}, now: expired)
            guard case .finished(let receipt) = phase else { return XCTFail("The failed create still holds a pending Run.") }
            XCTAssertNil(receipt.exit)
            XCTAssertFalse(receipt.succeeded)
            XCTAssertEqual(receipt.absenceSHA256, empty.semanticSHA256)
            XCTAssertEqual(try journal.admit(intent, assignment: assignment, authority: .worker(authority),
                requireLink: {}, now: expired), phase)
        }
    }

    func testWorkerRunRejectsRetiredLinkAndSupersededAssignment() throws {
        try withTemporaryStore { store, _ in
            let member = AssignmentMember()
            let (intent, assignment, authority) = try prepareWorkerRun(store, member: member)
            let journal = ClusterWorkerRunJournal(store: store)
            _ = try journal.admit(intent, assignment: assignment, authority: .worker(authority), requireLink: {})
            let empty = try runInventory(intent)
            var checks = 0
            XCTAssertThrowsError(try journal.claimCreate(intent, assignment: assignment, authority: .worker(authority), inventory: empty) {
                checks += 1
                if checks == 2 { throw ClusterAssignmentStateError.invalidAuthority }
            })
            XCTAssertEqual(try journal.admit(intent, assignment: assignment, authority: .worker(authority), requireLink: {}), .admitted)
            let successor = try member.assignment(project: intent.assignment.projectUUID, generation: 2)
            _ = try ClusterWorkerAssignmentJournal(store: store).accept(
                successor.binding, inputs: successor.inputs, operationUUID: UUID(), authority: authority)
            XCTAssertThrowsError(try journal.claimCreate(intent, assignment: assignment, authority: .worker(authority), inventory: empty, requireLink: {})) {
                XCTAssertEqual($0 as? ClusterAssignmentStateError, .staleAssignment)
            }
        }
    }

    func testWorkerRunSecretBindingsFenceCreateAndTerminalReceipt() throws {
        try withTemporaryStore { store, _ in
            let (intent, assignment, member) = try prepareWorkerRun(store, member: AssignmentMember(), secretNames: ["API_TOKEN"])
            let authority = ClusterWorkerRunJournal.Authority.worker(member)
            let journal = ClusterWorkerRunJournal(store: store)
            let binding = try XCTUnwrap(intent.secretBindings().first)
            let unrelated = try ClusterRunSecretBinding(operationUUID: UUID(), workloadUUID: binding.workloadUUID, name: binding.name)
            XCTAssertNotEqual(unrelated.storageUUID, binding.storageUUID)
            let empty = try runInventory(intent)
            XCTAssertEqual(try journal.admit(intent, assignment: assignment, authority: authority, requireLink: {}), .admitted)
            XCTAssertThrowsError(try journal.claimCreate(intent, assignment: assignment, authority: authority, inventory: empty, requireLink: {})) {
                XCTAssertEqual($0 as? ClusterRunSecretBindingError, .notInstalled)
            }
            XCTAssertThrowsError(try journal.markSecretInstalled(unrelated, intent: intent, assignment: assignment,
                authority: authority, requireLink: {})) {
                XCTAssertEqual($0 as? ClusterRunSecretBindingError, .invalidScope)
            }
            try journal.markSecretInstalled(binding, intent: intent, assignment: assignment, authority: authority, requireLink: {})
            XCTAssertTrue(try journal.claimCreate(intent, assignment: assignment, authority: authority, inventory: empty, requireLink: {}))

            let reopened = ClusterWorkerRunJournal(store: SQLiteStateStore(configuration: store.configuration))
            let expired = Date(timeIntervalSince1970: Double(intent.dispatchDeadlineMilliseconds + 100) / 1_000)
            XCTAssertThrowsError(try reopened.observe(intent, assignment: assignment, authority: authority,
                inventory: empty, afterRunCreateDeadline: true, requireLink: {}, now: expired)) {
                XCTAssertEqual($0 as? ClusterRunSecretBindingError, .notRevoked)
            }
            try reopened.beginSecretRevocation(binding, intent: intent, assignment: assignment, authority: authority, requireLink: {})
            XCTAssertThrowsError(try reopened.requirePhase(.creating, intent: intent, assignment: assignment, authority: authority, requireLink: {})) {
                XCTAssertEqual($0 as? ClusterRunSecretBindingError, .notInstalled)
            }
            try reopened.markSecretRevoked(binding, intent: intent, assignment: assignment, authority: authority, requireLink: {})
            try reopened.markSecretRevoked(binding, intent: intent, assignment: assignment, authority: authority, requireLink: {})
            let finished = try reopened.observe(intent, assignment: assignment, authority: authority,
                inventory: empty, afterRunCreateDeadline: true, requireLink: {}, now: expired)
            guard case .finished(let receipt) = finished else { return XCTFail("Expected a terminal receipt after secret revocation") }
            XCTAssertEqual(receipt.absenceSHA256, empty.semanticSHA256)
        }
    }

    private func prepareWorkerRun(
        _ store: SQLiteStateStore, member: AssignmentMember, secretNames: [String]? = nil, fresh: Bool = false
    ) throws -> (ClusterWorkerRunIntent, ClusterAcceptedAssignment?, ClusterWorkerAssignmentAuthority) {
        try member.install(in: store)
        let authority = try member.authority()
        let project = UUID()
        let base = UUID()
        let assigned = try member.assignment(project: project, generation: 1)
        let journal = ClusterWorkerAssignmentJournal(store: store)
        if !fresh {
            _ = try journal.accept(assigned.binding, inputs: assigned.inputs, operationUUID: base, authority: authority)
        }
        let assignment = try journal.current(project: project)
        let operation = UUID()
        let ownership = RuntimeInventoryOwnershipEvidence(resourceUUID: ClusterWorkerRunIntent.resourceUUID(operationUUID: operation),
            projectUUID: project.uuidString.lowercased(), resourceGeneration: 1, projectGeneration: 1,
            providerID: .appleContainerization, providerGeneration: 1, fencingToken: ClusterWorkerRunIntent.fencingToken(operationUUID: operation))
        let intent = try ClusterWorkerRunIntent(operationUUID: operation, baseOperationUUID: base, assignment: assigned.binding,
            nodeUUID: member.worker, projectName: "demo", serviceName: "api", ownership: ownership,
            nodePlanSHA256: String(repeating: "a", count: 64), capabilitySHA256: String(repeating: "b", count: 64),
            imageDescriptorDigest: "sha256:" + String(repeating: "c", count: 64), confirmationSHA256: String(repeating: "d", count: 64),
            subjectID: "test-run-operator", timeoutSeconds: 20,
            dispatchDeadlineMilliseconds: Int64(Date().addingTimeInterval(60).timeIntervalSince1970 * 1_000), fresh: fresh ? true : nil, secretNames: secretNames)
        return (intent, assignment, authority)
    }

    private func runInventory(
        _ intent: ClusterWorkerRunIntent, instance: UUID? = nil, exit: RuntimeInventoryInitExit? = nil,
        lifecycle: RuntimeInventoryLifecycleState? = nil
    ) throws -> RuntimeInventory {
        let containers = instance.map {
            [RuntimeInventoryContainer(runtimeID: $0.uuidString.lowercased(), name: intent.identity.managedResourceIdentifier,
                imageReference: "example.local/demo:1", lifecycle: lifecycle ?? (exit == nil ? .stopped : .exited),
                health: .init(availability: .unsupported), labels: [.init(key: RuntimeManagedResourceIdentity.managedLabel, value: "true")],
                ownership: intent.ownership, initExit: exit, initConfiguration: .init(executable: "/bin/true", arguments: [], environment: []),
                ports: [], mounts: [], networks: [], services: [])]
        } ?? []
        let inventory = try RuntimeInventoryBuilder.build(machine: .init(state: .running, operatingSystem: "macos",
            architecture: "arm64", runtimeVersion: "test", services: []), containers: containers, images: [], networks: [], volumes: [])
        return try RuntimeInventoryBuilder.markRuntimeListAuthoritative(inventory, source: .appleContainerizationRuntimeList)
    }
}

private struct AssignmentMember {
    let cluster = UUID()
    let worker = UUID()
    let control = UUID()
    let caDER: Data
    var ca: String { SHA256.hash(data: caDER).map { String(format: "%02x", $0) }.joined() }

    init(caDER: Data = Data(UUID().uuidString.utf8)) {
        self.caDER = caDER
    }

    func authority(
        epoch: Int64 = 1, release: String = HostwrightIdentity.version, expiresAt: Date = Date().addingTimeInterval(120)
    ) throws -> ClusterWorkerAssignmentAuthority {
        try ClusterWorkerAssignmentAuthority(
            clusterUUID: cluster, nodeUUID: worker, controlNodeUUID: control, caSHA256: ca,
            certificateGeneration: 1, membershipEpoch: epoch, controlRelease: release, expiresAt: expiresAt
        )
    }

    func install(in store: SQLiteStateStore) throws {
        try store.migrate()
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try connection.run("DELETE FROM cluster_membership WHERE singleton = 1")
                try connection.run(
                    """
                    INSERT INTO cluster_membership (
                        singleton, cluster_uuid, node_uuid, control_node_uuid, ca_certificate_sha256, certificate_generation, membership_epoch
                    ) VALUES (1, ?, ?, ?, ?, 1, 1)
                    """,
                    bindings: [.text(cluster.uuidString.lowercased()), .text(worker.uuidString.lowercased()),
                               .text(control.uuidString.lowercased()), .text(ca)]
                )
            }
        }
    }

    func assignment(project: UUID, generation: Int64) throws -> (binding: ClusterAssignmentBinding, inputs: ClusterAssignmentRecoveryInputs) {
        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: "version: 3\nproject: demo\n",
            canonicalPlacementMapJSON: """
                {"projectUUID":"\(project.uuidString)","replicas":[{"epoch":1,"nodeUUID":"\(worker.uuidString)","replicaIndex":0,"serviceName":"api"}]}
                """
        )
        let binding = try ClusterAssignmentBinding(
            assignmentUUID: UUID(), projectUUID: project, generation: generation, fencingToken: UUID(),
            manifestSHA256: inputs.manifestSHA256, placementMapSHA256: inputs.placementMapSHA256,
            nodePlanSHA256: String(repeating: "a", count: 64)
        )
        return (binding, inputs)
    }
}
