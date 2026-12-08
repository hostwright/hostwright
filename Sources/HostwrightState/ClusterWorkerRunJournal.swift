import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightObservability
import HostwrightRuntime

package struct ClusterWorkerRunIntent: Codable, Equatable, Sendable {
    package let operationUUID: UUID
    package let baseOperationUUID: UUID
    package let assignment: ClusterAssignmentBinding
    package let nodeUUID: UUID
    package let projectName: String
    package let serviceName: String
    package let ownership: RuntimeInventoryOwnershipEvidence
    package let nodePlanSHA256: String
    package let capabilitySHA256: String
    package let imageDescriptorDigest: String
    package let confirmationSHA256: String
    package let subjectID: String
    package let timeoutSeconds: Int64
    package let dispatchDeadlineMilliseconds: Int64
    package let fresh: Bool?
    package let secretNames: [String]?

    package init(
        operationUUID: UUID, baseOperationUUID: UUID, assignment: ClusterAssignmentBinding, nodeUUID: UUID,
        projectName: String, serviceName: String, ownership: RuntimeInventoryOwnershipEvidence, nodePlanSHA256: String,
        capabilitySHA256: String, imageDescriptorDigest: String, confirmationSHA256: String, subjectID: String,
        timeoutSeconds: Int64, dispatchDeadlineMilliseconds: Int64, fresh: Bool? = nil, secretNames: [String]? = nil
    ) throws {
        self.operationUUID = operationUUID
        self.baseOperationUUID = baseOperationUUID
        self.assignment = assignment
        self.nodeUUID = nodeUUID
        self.projectName = projectName
        self.serviceName = serviceName
        self.ownership = ownership
        self.nodePlanSHA256 = nodePlanSHA256
        self.capabilitySHA256 = capabilitySHA256
        self.imageDescriptorDigest = imageDescriptorDigest
        self.confirmationSHA256 = confirmationSHA256
        self.subjectID = subjectID
        self.timeoutSeconds = timeoutSeconds
        self.dispatchDeadlineMilliseconds = dispatchDeadlineMilliseconds
        self.fresh = fresh
        self.secretNames = secretNames
        try validate()
    }

    package static func resourceUUID(operationUUID: UUID) -> String {
        HostwrightResourceUUID.legacy(kind: "cluster-ephemeral-run-resource", identifier: operationUUID.uuidString.lowercased())
    }

    package static func fencingToken(operationUUID: UUID) -> String {
        HostwrightResourceUUID.legacy(kind: "cluster-ephemeral-run-fence", identifier: operationUUID.uuidString.lowercased())
    }

    package var identity: RuntimeServiceIdentity {
        Self.identity(operationUUID: operationUUID, projectName: projectName, serviceName: serviceName)
    }

    package static func identity(operationUUID: UUID, projectName: String, serviceName: String) -> RuntimeServiceIdentity {
        RuntimeServiceIdentity(projectName: projectName, serviceName: serviceName,
            instanceName: "run-" + operationUUID.uuidString.lowercased())
    }

    package var runtimeContext: RuntimeMutationContext {
        RuntimeMutationContext(providerID: ownership.providerID, capabilitySHA256: capabilitySHA256,
            operationID: operationUUID.uuidString.lowercased(), resourceUUID: ownership.resourceUUID,
            resourceGeneration: ownership.resourceGeneration, projectResourceUUID: ownership.projectUUID,
            projectGeneration: ownership.projectGeneration, providerGeneration: ownership.providerGeneration,
            fencingToken: ownership.fencingToken, clusterNodeUUID: nodeUUID)
    }

    package func validate() throws {
        try ControlIdentityValidation.identifier(subjectID, named: "cluster run subject")
        guard Set([operationUUID, baseOperationUUID, nodeUUID, assignment.assignmentUUID, assignment.projectUUID]).count == 5,
              projectName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil,
              serviceName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil,
              ownership.providerID == .appleContainerization, runtimeContext.validationIssue == nil,
              ownership.resourceUUID == Self.resourceUUID(operationUUID: operationUUID),
              ownership.fencingToken == Self.fencingToken(operationUUID: operationUUID),
              ownership.projectUUID == assignment.projectUUID.uuidString.lowercased(),
              [nodePlanSHA256, capabilitySHA256, confirmationSHA256].allSatisfy(Self.isDigest),
              imageDescriptorDigest.hasPrefix("sha256:"), Self.isDigest(String(imageDescriptorDigest.dropFirst(7))),
              fresh != false, fresh == nil || assignment.generation == 1,
              ContainerizationHelperRunPayload.timeoutRange.contains(timeoutSeconds), dispatchDeadlineMilliseconds > 0 else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        _ = try secretBindings()
    }

    package func secretBindings() throws -> [ClusterRunSecretBinding] {
        guard let secretNames else { return [] }
        guard !secretNames.isEmpty, secretNames.count <= 128, Array(Set(secretNames)).sorted() == secretNames,
              let workload = UUID(uuidString: ownership.resourceUUID) else { throw ClusterRunSecretBindingError.invalidScope }
        return try secretNames.map { try ClusterRunSecretBinding(operationUUID: operationUUID, workloadUUID: workload, name: $0) }
    }

    private static func isDigest(_ value: String) -> Bool { value.wholeMatch(of: /[0-9a-f]{64}/) != nil }
}

package struct ClusterWorkerRunJournal: Sendable {
    package enum Authority: Sendable {
        case worker(ClusterWorkerAssignmentAuthority)
        case control(ClusterWorkerRemovalAuthority)

        var isControl: Bool {
            if case .control = self { return true }
            return false
        }

        var credentials: (digest: String, generation: Int64) {
            switch self {
            case .worker(let authority): (authority.caSHA256, authority.certificateGeneration)
            case .control(let authority): (authority.authoritySHA256, authority.authorityGeneration)
            }
        }
    }

    package struct Receipt: Codable, Equatable, Sendable {
        package let exit: RuntimeExitedInstance?
        package let absenceSHA256: String
        package let finishedAtMilliseconds: Int64
        package var succeeded: Bool { exit?.initExit.exitCode == 0 }

        package init(exit: RuntimeExitedInstance?, absenceSHA256: String, finishedAtMilliseconds: Int64) {
            self.exit = exit
            self.absenceSHA256 = absenceSHA256
            self.finishedAtMilliseconds = finishedAtMilliseconds
        }
    }

    package enum Phase: Codable, Equatable, Sendable {
        case admitted
        case creating
        case starting(UUID)
        case removing(instance: UUID, exit: RuntimeExitedInstance?)
        case finished(Receipt)
    }

    private struct Record: Codable, Equatable {
        let intent: ClusterWorkerRunIntent
        let authoritySHA256: String
        let certificateGeneration: Int64
        var phase: Phase
        var deadlineProtectedCreate: Bool? = nil
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func admit(
        _ intent: ClusterWorkerRunIntent, assignment: ClusterAcceptedAssignment?, authority: Authority,
        requireLink: () throws -> Void, now: Date = Date()
    ) throws -> Phase {
        try withCurrent(intent, assignment: assignment, authority: authority, requireLink: requireLink) { connection in
            if let saved = try load(intent, authority: authority, on: connection) { return saved.phase }
            let nowMilliseconds = Self.milliseconds(now)
            let credentials = authority.credentials
            let record = Record(intent: intent, authoritySHA256: credentials.digest,
                certificateGeneration: credentials.generation, phase: .admitted)
            let encoded = try Self.encode(record)
            let scope = Self.digest("hostwright.cluster.worker-run.scope.v1\n" + encoded)
            let options = Self.digest("hostwright.cluster.worker-run.execution.v1\n" +
                "\(intent.capabilitySHA256)\n\(intent.timeoutSeconds)\n\(intent.dispatchDeadlineMilliseconds)")
            let stamp = ISO8601DateFormatter().string(from: now)
            if !authority.isControl {
                try connection.run("""
                INSERT INTO cluster_ephemeral_runs (
                    operation_uuid, project_uuid, node_uuid, service_name, scope_sha256, manifest_sha256, node_plan_sha256,
                    execution_options_sha256, image_descriptor_digest, confirmation_sha256, authority_sha256,
                    certificate_generation, subject_id, planned_at_ms, confirmed_at_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, bindings: [.text(intent.operationID), .text(intent.ownership.projectUUID), .text(intent.nodeUUID.uuidString.lowercased()),
                    .text(intent.serviceName), .text(scope), .text(intent.assignment.manifestSHA256), .text(intent.nodePlanSHA256),
                    .text(options), .text(intent.imageDescriptorDigest), .text(intent.confirmationSHA256), .text(credentials.digest),
                    .int64(credentials.generation), .text(intent.subjectID), .int64(nowMilliseconds), .int64(nowMilliseconds)])
            }
            try connection.run("""
                INSERT INTO operation_ledger (
                    id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted
                ) VALUES (?, ?, ?, 'cluster.worker.run', 'recorded', ?, ?, ?)
                """, bindings: [.text(intent.ledgerID), .text(stamp), .text(stamp), .text(intent.operationID),
                    .text(intent.confirmationSHA256), .text(encoded)])
            for binding in try intent.secretBindings() {
                try binding.reserve(on: connection)
            }
            let accepted = try EventLedger.clusterRecord(
                .assignmentAccepted, operation: .init(clusterOperationUUID: intent.operationUUID), nodeUUID: intent.nodeUUID, timestamp: now
            )
            try EventLedger.insert(accepted.redacted(), on: connection)
            return .admitted
        }
    }

    package func claimCreate(
        _ intent: ClusterWorkerRunIntent, assignment: ClusterAcceptedAssignment?, authority: Authority,
        inventory: RuntimeInventory, requireLink: () throws -> Void, now: Date = Date()
    ) throws -> Bool {
        try withCurrent(intent, assignment: assignment, authority: authority, requireLink: requireLink) { connection in
            guard var record = try load(intent, authority: authority, on: connection) else { throw ClusterAssignmentStateError.invalidBinding }
            guard record.phase == .admitted, Self.milliseconds(now) < intent.dispatchDeadlineMilliseconds else { return false }
            try ClusterRunSecretBinding.requireInstalled(intent, on: connection)
            guard try ownedContainer(inventory, intent: intent) == nil else { throw ClusterAssignmentStateError.conflictingReplay }
            record.phase = .creating
            record.deadlineProtectedCreate = true
            try save(record, on: connection, now: now)
            return true
        }
    }

    package func observe(
        _ intent: ClusterWorkerRunIntent, assignment: ClusterAcceptedAssignment?, authority: Authority,
        inventory: RuntimeInventory, afterRunCreateDeadline: Bool = false, requireLink: () throws -> Void, now: Date = Date()
    ) throws -> Phase {
        try withCurrent(intent, assignment: assignment, authority: authority, requireLink: requireLink) { connection in
            guard var record = try load(intent, authority: authority, on: connection) else { throw ClusterAssignmentStateError.invalidBinding }
            if case .finished = record.phase { return record.phase }
            let native = try ownedContainer(inventory, intent: intent)
            let current = record.phase
            let expired = Self.milliseconds(now) >= intent.dispatchDeadlineMilliseconds
            switch (current, native) {
            case (.admitted, nil) where expired:
                try finish(&record, exit: nil, inventory: inventory, on: connection, now: now, authority: authority)
            case (.creating, nil) where expired && afterRunCreateDeadline && record.deadlineProtectedCreate == true:
                try finish(&record, exit: nil, inventory: inventory, on: connection, now: now, authority: authority)
            case (.creating, .some(let observed)) where observed.isInactive:
                let instance = try instanceUUID(observed)
                record.phase = expired ? .removing(instance: instance, exit: nil) : .starting(instance)
            case (.creating, .some(let observed)) where expired && observed.lifecycle == .failed:
                // Passive inventory also reports a prepared create as failed. Exact deletion checks that the helper can retire it.
                record.phase = .removing(instance: try instanceUUID(observed), exit: nil)
            case (.starting(let instance), .some(let observed)):
                guard try instanceUUID(observed) == instance else { throw ClusterAssignmentStateError.conflictingReplay }
                if observed.lifecycle == .exited {
                    guard let initExit = observed.initExit, initExit.operationID == intent.operationID else {
                        throw ClusterAssignmentStateError.conflictingReplay
                    }
                    record.phase = .removing(instance: instance,
                        exit: RuntimeExitedInstance(runtimeInstanceID: observed.runtimeID, initExit: initExit))
                } else if expired && observed.isInactive {
                    record.phase = .removing(instance: instance, exit: nil)
                }
            case (.removing(_, let exit), nil):
                try finish(&record, exit: exit, inventory: inventory, on: connection, now: now, authority: authority)
            case (.removing(let instance, let exit), .some(let observed)):
                guard try instanceUUID(observed) == instance else { throw ClusterAssignmentStateError.conflictingReplay }
                // A prepared native deletion reports failed until the helper verifies its absence.
                if observed.lifecycle != .failed,
                   !((exit == nil && observed.isInactive) ||
                     (exit != nil && observed.lifecycle == .exited && observed.initExit == exit?.initExit)) {
                    throw ClusterAssignmentStateError.conflictingReplay
                }
            default:
                break
            }
            if current != record.phase { try save(record, on: connection, now: now) }
            return record.phase
        }
    }

    package func requirePhase(
        _ phase: Phase, intent: ClusterWorkerRunIntent, assignment: ClusterAcceptedAssignment?,
        authority: Authority, requireLink: () throws -> Void
    ) throws {
        try withCurrent(intent, assignment: assignment, authority: authority, requireLink: requireLink) { connection in
            guard try load(intent, authority: authority, on: connection)?.phase == phase else {
                throw ClusterAssignmentStateError.conflictingReplay
            }
            switch phase {
            case .creating, .starting:
                try ClusterRunSecretBinding.requireInstalled(intent, on: connection)
            default:
                break
            }
        }
    }

    package func markSecretInstalled(
        _ binding: ClusterRunSecretBinding, intent: ClusterWorkerRunIntent, assignment: ClusterAcceptedAssignment?,
        authority: Authority, requireLink: () throws -> Void
    ) throws {
        try withSecretBinding(binding, intent: intent, assignment: assignment, authority: authority, requireLink: requireLink) { record, connection in
            guard record.phase == .admitted else { throw ClusterRunSecretBindingError.invalidScope }
            try binding.transition(from: ["reserved"], to: "installed", on: connection)
        }
    }

    package func beginSecretRevocation(
        _ binding: ClusterRunSecretBinding, intent: ClusterWorkerRunIntent, assignment: ClusterAcceptedAssignment?,
        authority: Authority, requireLink: () throws -> Void
    ) throws {
        try withSecretBinding(binding, intent: intent, assignment: assignment, authority: authority, requireLink: requireLink) { record, connection in
            if case .finished = record.phase { throw ClusterRunSecretBindingError.invalidScope }
            try binding.transition(from: ["reserved", "installed"], to: "revoking", on: connection)
        }
    }

    package func markSecretRevoked(
        _ binding: ClusterRunSecretBinding, intent: ClusterWorkerRunIntent, assignment: ClusterAcceptedAssignment?,
        authority: Authority, requireLink: () throws -> Void
    ) throws {
        try withSecretBinding(binding, intent: intent, assignment: assignment, authority: authority, requireLink: requireLink) { _, connection in
            try binding.transition(from: ["revoking"], to: "revoked", on: connection)
        }
    }

    private func withSecretBinding(
        _ binding: ClusterRunSecretBinding, intent: ClusterWorkerRunIntent, assignment: ClusterAcceptedAssignment?,
        authority: Authority, requireLink: () throws -> Void, body: (Record, SQLiteConnection) throws -> Void
    ) throws {
        try withCurrent(intent, assignment: assignment, authority: authority, requireLink: requireLink) { connection in
            guard try intent.secretBindings().contains(binding), let record = try load(intent, authority: authority, on: connection) else {
                throw ClusterRunSecretBindingError.invalidScope
            }
            try body(record, connection)
        }
    }

    private func withCurrent<T>(
        _ intent: ClusterWorkerRunIntent, assignment: ClusterAcceptedAssignment?, authority: Authority,
        requireLink: () throws -> Void, body: (SQLiteConnection) throws -> T
    ) throws -> T {
        try intent.validate()
        if let assignment {
            guard intent.fresh == nil, intent.assignment == assignment.binding,
                  intent.baseOperationUUID == assignment.clusterOperationUUID,
                  intent.nodeUUID == assignment.nodeUUID else { throw ClusterAssignmentStateError.invalidBinding }
        } else if intent.fresh != true {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try Task.checkCancellation()
        try requireLink()
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                switch authority {
                case .worker(let worker):
                    guard worker.nodeUUID == intent.nodeUUID else { throw ClusterAssignmentStateError.invalidBinding }
                    if let assignment {
                        guard worker.controlNodeUUID == assignment.controlNodeUUID else {
                            throw ClusterAssignmentStateError.invalidBinding
                        }
                        try worker.require(on: connection)
                        try assignment.requireCurrent(on: connection)
                    } else {
                        try worker.requireFreshRunProject(intent.assignment.projectUUID, on: connection)
                    }
                case .control(let control):
                    try ClusterControlRunJournal.requireLocalExecution(intent, assignment: assignment, authority: control, on: connection)
                }
                let value = try body(connection)
                try requireLink()
                try Task.checkCancellation()
                return value
            }
        }
    }

    private func load(_ intent: ClusterWorkerRunIntent, authority: Authority, on connection: SQLiteConnection) throws -> Record? {
        let row = try connection.query("""
            SELECT ledger.planned_action_type, ledger.idempotency_key, ledger.plan_hash,
                CASE WHEN length(CAST(ledger.payload_json_redacted AS BLOB)) <= 16384 THEN ledger.payload_json_redacted END,
                run.finished_at_ms, run.terminal_status
            FROM cluster_ephemeral_runs run LEFT JOIN operation_ledger ledger ON ledger.id = ?
            WHERE run.operation_uuid = ?
            """, bindings: [.text(intent.ledgerID), .text(intent.operationID)]).first
        guard let row else { return nil }
        if authority.isControl && row[0] == nil && row[4] == nil && row[5] == nil { return nil }
        guard row[0] == "cluster.worker.run", row[1] == intent.operationID, row[2] == intent.confirmationSHA256,
              let payload = row[3] else { throw ClusterAssignmentStateError.conflictingReplay }
        let record = try JSONDecoder().decode(Record.self, from: Data(payload.utf8))
        guard try Self.encode(record) == payload, record.intent == intent,
              record.authoritySHA256 == authority.credentials.digest, record.certificateGeneration == authority.credentials.generation else {
            throw ClusterAssignmentStateError.conflictingReplay
        }
        if case .finished(let receipt) = record.phase {
            let state = receipt.succeeded ? "executed" : "failed"
            guard row[4] == String(receipt.finishedAtMilliseconds), row[5] == state else {
                throw ClusterAssignmentStateError.conflictingReplay
            }
        } else if row[4] != nil || row[5] != nil {
            throw ClusterAssignmentStateError.conflictingReplay
        }
        return record
    }

    private func save(_ record: Record, on connection: SQLiteConnection, now: Date) throws {
        try connection.run("UPDATE operation_ledger SET updated_at = ?, payload_json_redacted = ? WHERE id = ?",
            bindings: [.text(ISO8601DateFormatter().string(from: now)), .text(try Self.encode(record)), .text(record.intent.ledgerID)])
        guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.conflictingReplay }
    }

    private func finish(_ record: inout Record, exit: RuntimeExitedInstance?, inventory: RuntimeInventory,
                        on connection: SQLiteConnection, now: Date, authority: Authority? = nil) throws {
        try ClusterRunSecretBinding.requireRevoked(record.intent, on: connection)
        let receipt = Receipt(exit: exit, absenceSHA256: inventory.semanticSHA256, finishedAtMilliseconds: Self.milliseconds(now))
        if case .control(let control) = authority {
            try ClusterControlRunJournal.finishLocal(record.intent, receipt: receipt, authority: control, now: now, on: connection)
        } else {
            try connection.run("UPDATE cluster_ephemeral_runs SET finished_at_ms = ?, terminal_status = ? WHERE operation_uuid = ? AND finished_at_ms IS NULL",
                bindings: [.int64(receipt.finishedAtMilliseconds), .text(receipt.succeeded ? "executed" : "failed"), .text(record.intent.operationID)])
            guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.conflictingReplay }
            if receipt.succeeded {
                try EventLedger.insertAssignmentCompletion(operation: record.intent.operationUUID, node: record.intent.nodeUUID,
                    timestamp: now, on: connection)
            }
        }
        record.phase = .finished(receipt)
    }

    private func ownedContainer(_ inventory: RuntimeInventory, intent: ClusterWorkerRunIntent) throws -> RuntimeInventoryContainer? {
        guard inventory.authority == .appleContainerizationRuntimeList else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let candidates = inventory.containers.filter {
            $0.name == intent.identity.managedResourceIdentifier || $0.ownership?.resourceUUID == intent.ownership.resourceUUID
        }
        guard let container = candidates.first else { return nil }
        guard candidates.count == 1, container.name == intent.identity.managedResourceIdentifier, container.ownership == intent.ownership else {
            throw ClusterAssignmentStateError.conflictingReplay
        }
        return container
    }

    private func instanceUUID(_ container: RuntimeInventoryContainer) throws -> UUID {
        guard let instance = UUID(uuidString: container.runtimeID), instance != container.ownership.flatMap({ UUID(uuidString: $0.resourceUUID) }) else {
            throw ClusterAssignmentStateError.conflictingReplay
        }
        return instance
    }

    private static func encode(_ record: Record) throws -> String {
        String(decoding: try ControlPlaneCanonicalJSON.encode(record), as: UTF8.self)
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func milliseconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1_000) }
}

private extension RuntimeInventoryContainer {
    var isInactive: Bool { [.created, .stopped].contains(lifecycle) && initExit == nil }
}

private extension ClusterWorkerRunIntent {
    var operationID: String { operationUUID.uuidString.lowercased() }
    var ledgerID: String { "cluster-worker-run:\(operationID)" }
}

extension ClusterWorkerRunJournal {
    static func resetWork(_ member: ClusterWorkerResetRepository.Membership, on connection: SQLiteConnection) throws
        -> (targets: [ClusterWorkerResetRepository.Target], secrets: [ClusterRunSecretBinding]) {
        let entries = try resetEntries(member, on: connection)
        let bindings = try entries.flatMap { try $0.record.intent.secretBindings() }
        let stored = try connection.query("""
            SELECT secret.operation_uuid, secret.workload_uuid, secret.name
            FROM cluster_ephemeral_run_secrets secret JOIN cluster_ephemeral_runs run USING (operation_uuid)
            WHERE run.node_uuid = ? AND (run.finished_at_ms IS NULL OR secret.phase != 'revoked')
            ORDER BY secret.operation_uuid, secret.name
            """, bindings: [.text(member.nodeUUID.uuidString.lowercased())])
        let expected = bindings.map {
            [$0.operationUUID.uuidString.lowercased(), $0.workloadUUID.uuidString.lowercased(), $0.name]
        }
        guard stored == expected else { throw ClusterWorkerResetError.cleanupIncomplete }
        return (entries.map(\.target), bindings)
    }

    func recordResetRunExit(
        _ target: ClusterWorkerResetRepository.Target, member: ClusterWorkerResetRepository.Membership, inventory: RuntimeInventory,
        on connection: SQLiteConnection, now: Date
    ) throws {
        guard let entry = try Self.resetEntries(member, on: connection).first(where: { $0.target == target }),
              let container = try target.matchingRunContainer(in: inventory), container.lifecycle == .exited,
              let exit = container.initExit, exit.operationID == entry.record.intent.operationID else {
            throw ClusterWorkerResetError.cleanupIncomplete
        }
        let instance = try instanceUUID(container)
        let observed = RuntimeExitedInstance(runtimeInstanceID: container.runtimeID, initExit: exit)
        guard observed.isValid else { throw ClusterWorkerResetError.cleanupIncomplete }
        var record = entry.record
        let retiring = Phase.removing(instance: instance, exit: observed)
        if record.phase == retiring { return }
        guard record.phase == .starting(instance) || record.phase == .removing(instance: instance, exit: nil) else {
            throw ClusterWorkerResetError.cleanupIncomplete
        }
        record.phase = retiring
        try save(record, on: connection, now: now)
    }

    func finishResetRuns(
        _ member: ClusterWorkerResetRepository.Membership, inventory: RuntimeInventory?, on connection: SQLiteConnection, now: Date,
        recordFinished: Bool = true
    ) throws -> [ClusterRunRemovalProof.Run] {
        let entries = try Self.resetEntries(member, on: connection)
        guard !entries.isEmpty else { return [] }
        guard let inventory else { throw ClusterWorkerResetError.cleanupIncomplete }
        return try entries.compactMap { entry -> ClusterRunRemovalProof.Run? in
            guard try entry.target.matchingRunContainer(in: inventory) == nil else {
                throw ClusterWorkerResetError.cleanupIncomplete
            }
            var record = entry.record
            let exit: RuntimeExitedInstance? = switch record.phase {
            case .removing(_, let exit): exit
            default: nil
            }
            if recordFinished {
                try finish(&record, exit: exit, inventory: inventory, on: connection, now: now)
                try save(record, on: connection, now: now)
            }
            // An absent record alone cannot attest that a dispatched Create will never publish.
            guard entry.record.phase != .creating else { return nil }
            let receipt = Receipt(exit: exit, absenceSHA256: inventory.semanticSHA256, finishedAtMilliseconds: Self.milliseconds(now))
            let reference = ClusterRunRemovalProof.Reference(projectUUID: record.intent.assignment.projectUUID,
                operationUUID: record.intent.operationUUID, confirmationSHA256: record.intent.confirmationSHA256)
            return .init(reference: reference, receipt: receipt)
        }
    }

    static func permitsRemovalAbsenceProbe(
        _ reference: ClusterRunRemovalProof.Reference, member: ClusterWorkerResetRepository.Membership, on connection: SQLiteConnection
    ) throws -> Bool {
        guard let native = reference.nativeScope else { return false }
        let operation = reference.operationUUID.uuidString.lowercased()
        let runRow = try connection.query("SELECT finished_at_ms FROM cluster_ephemeral_runs WHERE operation_uuid = ?", bindings: [.text(operation)])
        let ledgerRow = try connection.query("SELECT 1 FROM operation_ledger WHERE id = ?", bindings: [.text("cluster-worker-run:\(operation)")])
        if runRow.isEmpty, ledgerRow.isEmpty { return true }
        guard runRow == [[nil]], !ledgerRow.isEmpty,
              let record = try resetEntries(member, on: connection).first(where: { $0.record.intent.operationUUID == reference.operationUUID })?.record,
              record.phase == .creating, record.deadlineProtectedCreate == true else { return false }
        let intent = record.intent
        return intent.assignment.projectUUID == reference.projectUUID && intent.confirmationSHA256 == reference.confirmationSHA256
            && intent.identity.managedResourceIdentifier == reference.nativeResourceIdentifier
            && intent.capabilitySHA256 == native.capabilitySHA256 && intent.dispatchDeadlineMilliseconds == native.dispatchDeadlineMilliseconds
    }

    static func removalAbsenceReceipt(
        _ reference: ClusterRunRemovalProof.Reference, inventory: RuntimeInventory, member: ClusterWorkerResetRepository.Membership,
        on connection: SQLiteConnection, now: Date
    ) throws -> Receipt {
        guard let native = reference.nativeScope, let identifier = reference.nativeResourceIdentifier,
              milliseconds(now) >= native.dispatchDeadlineMilliseconds,
              try permitsRemovalAbsenceProbe(reference, member: member, on: connection),
              inventory.authority == .appleContainerizationRuntimeList else { throw ClusterWorkerResetError.cleanupIncomplete }
        let resource = ClusterWorkerRunIntent.resourceUUID(operationUUID: reference.operationUUID)
        guard !inventory.containers.contains(where: {
            $0.name == identifier || $0.runtimeID == identifier || $0.runtimeID.lowercased() == resource
                || $0.ownership?.resourceUUID == resource
        }) else { throw ClusterWorkerResetError.cleanupIncomplete }
        return .init(exit: nil, absenceSHA256: inventory.semanticSHA256, finishedAtMilliseconds: milliseconds(now))
    }

    static func completedRemovalRun(
        _ reference: ClusterRunRemovalProof.Reference, member: ClusterWorkerResetRepository.Membership, on connection: SQLiteConnection
    ) throws -> ClusterRunRemovalProof.Run? {
        let operation = reference.operationUUID.uuidString.lowercased()
        guard let row = try connection.query("""
            SELECT run.finished_at_ms, run.terminal_status, run.authority_sha256, run.certificate_generation,
                   ledger.planned_action_type, ledger.idempotency_key, ledger.plan_hash,
                   CASE WHEN length(CAST(ledger.payload_json_redacted AS BLOB)) <= 16384 THEN ledger.payload_json_redacted END
            FROM cluster_ephemeral_runs run LEFT JOIN operation_ledger ledger ON ledger.id = 'cluster-worker-run:' || run.operation_uuid
            WHERE run.operation_uuid = ? AND run.project_uuid = ? AND run.confirmation_sha256 = ? AND run.node_uuid = ?
                AND run.finished_at_ms IS NOT NULL
            """, bindings: [.text(operation), .text(reference.projectUUID.uuidString.lowercased()), .text(reference.confirmationSHA256),
                .text(member.nodeUUID.uuidString.lowercased())]).first else { return nil }
        guard row[2] == member.authoritySHA256, row[4] == "cluster.worker.run", row[5] == operation,
              row[6] == reference.confirmationSHA256, let encoded = row[7] else { throw ClusterWorkerResetError.cleanupIncomplete }
        let record = try JSONDecoder().decode(Record.self, from: Data(encoded.utf8))
        let intent = record.intent
        try intent.validate()
        guard try Self.encode(record) == encoded, record.authoritySHA256 == member.authoritySHA256,
              record.certificateGeneration == row[3].flatMap(Int64.init), record.certificateGeneration <= member.generation,
              intent.nodeUUID == member.nodeUUID, intent.operationUUID == reference.operationUUID,
              intent.assignment.projectUUID == reference.projectUUID, intent.confirmationSHA256 == reference.confirmationSHA256,
              case .finished(let receipt) = record.phase, row[0] == String(receipt.finishedAtMilliseconds),
              row[1] == (receipt.succeeded ? "executed" : "failed") else { throw ClusterWorkerResetError.cleanupIncomplete }
        try requireResetAssignment(intent, member: member, on: connection)
        return .init(reference: reference, receipt: receipt)
    }

    private static func resetEntries(_ member: ClusterWorkerResetRepository.Membership, on connection: SQLiteConnection) throws
        -> [(target: ClusterWorkerResetRepository.Target, record: Record)] {
        let node = member.nodeUUID.uuidString.lowercased()
        let rows = try connection.query("""
            SELECT run.operation_uuid, run.project_uuid, run.manifest_sha256, run.node_plan_sha256, run.confirmation_sha256,
                   run.authority_sha256, run.certificate_generation, ledger.planned_action_type, ledger.idempotency_key, ledger.plan_hash,
                   CASE WHEN length(CAST(ledger.payload_json_redacted AS BLOB)) <= 16384 THEN ledger.payload_json_redacted END
            FROM cluster_ephemeral_runs run LEFT JOIN operation_ledger ledger ON ledger.id = 'cluster-worker-run:' || run.operation_uuid
            WHERE run.node_uuid = ? AND run.confirmed_at_ms IS NOT NULL AND run.finished_at_ms IS NULL
            ORDER BY run.operation_uuid LIMIT ?
            """, bindings: [.text(node), .int(RuntimeInventoryLimits.maximumContainers + 1)])
        guard rows.count <= RuntimeInventoryLimits.maximumContainers else { throw ClusterWorkerResetError.cleanupIncomplete }
        return try rows.map { row in
            guard row[5] == member.authoritySHA256, row[7] == "cluster.worker.run", row[8] == row[0], row[9] == row[4],
                  let payload = row[10] else { throw ClusterWorkerResetError.cleanupIncomplete }
            let record = try JSONDecoder().decode(Record.self, from: Data(payload.utf8))
            let intent = record.intent
            try intent.validate()
            guard try Self.encode(record) == payload, record.authoritySHA256 == member.authoritySHA256,
                  record.certificateGeneration == row[6].flatMap(Int64.init), record.certificateGeneration <= member.generation,
                  intent.operationID == row[0], intent.nodeUUID == member.nodeUUID, intent.ownership.projectUUID == row[1],
                  intent.assignment.manifestSHA256 == row[2], intent.nodePlanSHA256 == row[3], intent.confirmationSHA256 == row[4] else {
                throw ClusterWorkerResetError.cleanupIncomplete
            }
            try requireResetAssignment(intent, member: member, on: connection)
            let instance: UUID?
            switch record.phase {
            case .admitted, .creating: instance = nil
            case .starting(let value), .removing(let value, _): instance = value
            case .finished: throw ClusterWorkerResetError.cleanupIncomplete
            }
            let identity = intent.identity
            let target = ClusterWorkerResetRepository.Target(projectName: identity.projectName, serviceName: identity.serviceName,
                instanceName: identity.instanceName, resourceIdentifier: identity.managedResourceIdentifier, ownership: intent.ownership,
                placementID: intent.ownership.resourceUUID, placementEpoch: intent.assignment.generation,
                run: .init(context: intent.runtimeContext, nativeInstanceUUID: instance, createClaimed: record.phase != .admitted))
            return (target, record)
        }
    }

    private static func requireResetAssignment(
        _ intent: ClusterWorkerRunIntent, member: ClusterWorkerResetRepository.Membership, on connection: SQLiteConnection
    ) throws {
        if intent.fresh == true {
            let project = SQLiteValue.text(intent.assignment.projectUUID.uuidString.lowercased())
            guard try connection.query("""
                SELECT 1 FROM projects WHERE resource_uuid = ?
                UNION ALL
                SELECT 1 FROM cluster_accepted_assignments WHERE project_uuid = ?
                """, bindings: [project, project]).isEmpty else { throw ClusterWorkerResetError.cleanupIncomplete }
            return
        }
        let binding = intent.assignment
        guard try connection.query("""
            SELECT 1 FROM cluster_accepted_assignments assignment
            JOIN cluster_assignment_recovery_inputs input USING (assignment_uuid)
            WHERE assignment.assignment_uuid = ? AND assignment.project_uuid = ? AND assignment.cluster_uuid = ?
                AND assignment.generation = ? AND assignment.fencing_token = ? AND assignment.manifest_sha256 = ?
                AND assignment.placement_map_sha256 = ? AND assignment.node_plan_sha256 = ?
                AND input.cluster_uuid = assignment.cluster_uuid AND input.node_uuid = ? AND input.control_node_uuid = ?
                AND input.cluster_operation_uuid = ? AND input.authority_sha256 = ?
            """, bindings: [.text(binding.assignmentUUID.uuidString.lowercased()), .text(intent.ownership.projectUUID),
                .text(member.clusterUUID.uuidString.lowercased()), .int64(binding.generation), .text(binding.fencingToken.uuidString.lowercased()),
                .text(binding.manifestSHA256), .text(binding.placementMapSHA256), .text(binding.nodePlanSHA256),
                .text(member.nodeUUID.uuidString.lowercased()), .text(member.controlNodeUUID.uuidString.lowercased()),
                .text(intent.baseOperationUUID.uuidString.lowercased()), .text(member.authoritySHA256)]) == [["1"]] else {
            throw ClusterWorkerResetError.cleanupIncomplete
        }
    }
}
