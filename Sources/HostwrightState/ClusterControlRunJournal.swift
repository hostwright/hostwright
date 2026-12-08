import CryptoKit
import Foundation
import HostwrightControlPlane
import HostwrightObservability
import HostwrightRuntime
import HostwrightScheduler

package struct ClusterControlRunPlan: Codable, Equatable, Sendable {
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
    package let planJSON: String
    package let authority: ClusterInitialUpJournal.Options
    package let operatorGeneration: Int
    package let serverSHA256: String?
    package let placementPin: ClusterNodeRepository.PlacementPin
    package let charge: ResourceVector
    package let dispatchDeadlineMilliseconds: Int64
    package let fresh: Bool?

    package init(
        operationUUID: UUID, baseOperationUUID: UUID, assignment: ClusterAssignmentBinding, nodeUUID: UUID,
        projectName: String, serviceName: String, ownership: RuntimeInventoryOwnershipEvidence, nodePlanSHA256: String,
        capabilitySHA256: String, imageDescriptorDigest: String, planJSON: String, authority: ClusterInitialUpJournal.Options,
        operatorGeneration: Int, serverSHA256: String?, placementPin: ClusterNodeRepository.PlacementPin,
        charge: ResourceVector, dispatchDeadlineMilliseconds: Int64, fresh: Bool? = nil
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
        self.planJSON = planJSON
        self.authority = authority
        self.operatorGeneration = operatorGeneration
        self.serverSHA256 = serverSHA256
        self.placementPin = placementPin
        self.charge = charge
        self.dispatchDeadlineMilliseconds = dispatchDeadlineMilliseconds
        self.fresh = fresh
        try validate()
    }

    package func sha256() throws -> String {
        Self.hash(Data("hostwright.cluster.run.confirmation.v1\n".utf8) + (try ControlPlaneCanonicalJSON.encode(self)))
    }

    package func workerIntent() throws -> ClusterWorkerRunIntent {
        try ClusterWorkerRunIntent(operationUUID: operationUUID, baseOperationUUID: baseOperationUUID,
            assignment: assignment, nodeUUID: nodeUUID, projectName: projectName, serviceName: serviceName, ownership: ownership,
            nodePlanSHA256: nodePlanSHA256, capabilitySHA256: capabilitySHA256, imageDescriptorDigest: imageDescriptorDigest,
            confirmationSHA256: sha256(), subjectID: authority.subject, timeoutSeconds: Int64(authority.timeoutSeconds),
            dispatchDeadlineMilliseconds: dispatchDeadlineMilliseconds, fresh: fresh)
    }

    func validate() throws {
        let local = nodeUUID == authority.controlNodeUUID
        guard authority.parallelism == 1, (authority.controlManifestPath != nil) == local,
              authority.recoveryAuthorization == nil, authority.delegatedImageTrust == nil, operatorGeneration > 0,
              local ? serverSHA256 == nil : serverSHA256?.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              charge.resourceNames == ["cpu", "memory"] else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try Self.requirePlanDigest(planJSON, digest: nodePlanSHA256)
        _ = try workerIntent()
    }

    package static func requirePlanDigest(_ json: String, digest: String) throws {
        guard (2...(512 * 1_024)).contains(json.utf8.count),
              case .object(var fields) = try JSONDecoder().decode(ControlPlaneJSONValue.self, from: Data(json.utf8)),
              try ControlPlaneCanonicalJSON.encode(ControlPlaneJSONValue.object(fields)) == Data(json.utf8),
              fields.removeValue(forKey: "planSHA256") == .string(digest),
              try Self.hash(ControlPlaneCanonicalJSON.encode(ControlPlaneJSONValue.object(fields))) == digest else {
            throw ClusterAssignmentStateError.invalidBinding
        }
    }

    private static func hash(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

package struct ClusterControlRunJournal: Sendable {
    package struct Saved: Codable, Equatable, Sendable {
        package let plan: ClusterControlRunPlan
        package let receipt: ClusterWorkerRunJournal.Receipt?
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func allocation(node: UUID) throws -> (total: ResourceVector, runs: ResourceVector) {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let runs = try Self.activeCapacity(node, on: connection)
                let reservations = try store.schedulerAdmissions.activeCapacity(node, on: connection, includingRuns: false)
                return (try reservations.adding(runs), runs)
            }
        }
    }

    static func activeCapacity(_ node: UUID, on connection: SQLiteConnection) throws -> ResourceVector {
        guard try connection.query("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'cluster_ephemeral_runs'") == [["1"]] else {
            return .zero
        }
        let rows = try connection.query("""
            SELECT CASE WHEN ledger.idempotency_key = run.operation_uuid AND ledger.plan_hash = run.confirmation_sha256
                          AND json_valid(ledger.payload_json_redacted)
                        THEN json_extract(ledger.payload_json_redacted, '$.plan.charge') END
            FROM cluster_ephemeral_runs run LEFT JOIN operation_ledger ledger ON ledger.id = 'cluster-control-run:' || run.operation_uuid
            WHERE run.node_uuid = ? AND run.confirmed_at_ms IS NOT NULL AND run.finished_at_ms IS NULL
                AND (ledger.id IS NOT NULL OR NOT EXISTS (
                    SELECT 1 FROM operation_ledger worker
                    WHERE worker.id = 'cluster-worker-run:' || run.operation_uuid AND worker.planned_action_type = 'cluster.worker.run'
                ))
            ORDER BY run.operation_uuid
            """, bindings: [.text(key(node))])
        return try rows.reduce(.zero) { total, row in
            guard let json = row.first ?? nil, json.utf8.count <= 1_024 else {
                throw SchedulerAdmissionError.stateInvariant("cluster-run-capacity-charge")
            }
            let charge = try SchedulerAdmissionCanonicalJSON.vector(from: json)
            guard charge.resourceNames == ["cpu", "memory"] else {
                throw SchedulerAdmissionError.stateInvariant("cluster-run-capacity-charge")
            }
            return try total.adding(charge)
        }
    }

    package struct CapacityInputs: Equatable, Sendable {
        package struct Workload: Hashable, Sendable {
            package let project: UUID
            package let workload: UUID

            package init(project: UUID, workload: UUID) {
                self.project = project
                self.workload = workload
            }
        }

        package let placements: [ClusterInitialUpJournal.PlacementUsage]
        package let reservations: [Workload: ResourceVector]
        package let allocated: ResourceVector
    }

    package func capacityInputs(nodes: Set<UUID>, authority: ClusterWorkerRemovalAuthority) throws -> [UUID: CapacityInputs] {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let placements = try ClusterInitialUpJournal.placementUsage(on: nodes, authority: authority, on: connection)
                return try Dictionary(uniqueKeysWithValues: nodes.map { node in
                    (node, try capacityInputs(node: node, placements: placements, on: connection))
                })
            }
        }
    }

    private func capacityInputs(
        node: UUID, placements: [ClusterInitialUpJournal.PlacementUsage], on connection: SQLiteConnection
    ) throws -> CapacityInputs {
        let rows = try connection.query("""
            SELECT project_uuid, workload_uuid, resource_vector_json
            FROM scheduler_reservations
            WHERE node_uuid = ? AND status IN ('pending', 'committed', 'release-pending', 'fenced')
            ORDER BY reservation_id
            """, bindings: [.text(Self.key(node))])
        var reservations: [CapacityInputs.Workload: ResourceVector] = [:]
        var allocated = try Self.activeCapacity(node, on: connection)
        for row in rows {
            guard let project = row[0].flatMap(UUID.init(uuidString:)), let workload = row[1].flatMap(UUID.init(uuidString:)),
                  let json = row[2] else { throw SchedulerAdmissionError.stateInvariant("cluster-run-reservation") }
            let resources = try SchedulerAdmissionCanonicalJSON.vector(from: json)
            let key = CapacityInputs.Workload(project: project, workload: workload)
            reservations[key] = try reservations[key, default: .zero].adding(resources)
            allocated = try allocated.adding(resources)
        }
        let localPlacements = placements.compactMap { placement -> ClusterInitialUpJournal.PlacementUsage? in
            guard placement.nodes.contains(node) else { return nil }
            return .init(projectUUID: placement.projectUUID, subject: placement.subject, inputs: placement.inputs, nodes: [node])
        }
        return CapacityInputs(placements: localPlacements, reservations: reservations, allocated: allocated)
    }

    package func hasPendingRun(project: UUID) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { try Self.hasPendingRun(project: project, on: $0) }
    }

    static func hasPendingRun(project: UUID, on connection: SQLiteConnection) throws -> Bool {
        try !connection.query("""
            SELECT 1 FROM cluster_ephemeral_runs
            WHERE project_uuid = ? AND confirmed_at_ms IS NOT NULL AND finished_at_ms IS NULL LIMIT 1
            """, bindings: [.text(key(project))]).isEmpty
    }

    package func load(project: UUID, confirmation: String, authority: ClusterWorkerRemovalAuthority) throws -> Saved? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try ClusterInitialUpJournal.requireAuthority(authority, on: connection)
                guard let saved = try Self.read(project: project, confirmation: confirmation, on: connection) else { return nil }
                try Self.requireOperator(saved.plan, authority: authority, on: connection)
                return saved
            }
        }
    }

    package func begin(
        _ plan: ClusterControlRunPlan, confirmation: String, authority: ClusterWorkerRemovalAuthority,
        capacityInputs expected: CapacityInputs, assignedCharge: ResourceVector, now: Date = Date()
    ) throws -> Saved {
        try plan.validate()
        guard try plan.sha256() == confirmation else { throw ClusterAssignmentStateError.conflictingReplay }
        let stamp = Self.milliseconds(now)
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try ClusterInitialUpJournal.requireAuthority(authority, on: connection)
                try Self.requireOperator(plan, authority: authority, on: connection)
                if let existing = try Self.read(project: plan.assignment.projectUUID, confirmation: confirmation, on: connection) {
                    guard existing.plan == plan else { throw ClusterAssignmentStateError.conflictingReplay }
                    return existing
                }
                guard stamp < plan.dispatchDeadlineMilliseconds,
                      try !ClusterInitialUpJournal.hasUnsettledReplicaDisruptions(project: plan.assignment.projectUUID, on: connection) else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                try Self.requireRunnable(plan, authority: authority, now: stamp, on: connection)
                let capacity = try ClusterNodeRepository.requirePlacementCapacity(
                    node: plan.nodeUUID, pin: plan.placementPin, role: plan.nodeUUID == authority.controlNodeUUID ? .control : .worker,
                    now: stamp, on: connection
                )
                let placements = try ClusterInitialUpJournal.placementUsage(on: [plan.nodeUUID], authority: authority, on: connection)
                let current = try capacityInputs(node: plan.nodeUUID, placements: placements, on: connection)
                guard current == expected else { throw SchedulerAdmissionError.staleInput(field: "cluster-run-allocation") }
                let used = try current.allocated.adding(assignedCharge)
                let available = try ResourceVector(Dictionary(uniqueKeysWithValues: capacity.resourceNames.map {
                    ($0, capacity[$0] - min(capacity[$0], used[$0]))
                }))
                guard plan.charge.fits(in: available) else {
                    throw SchedulerAdmissionError.insufficientCapacity(nodeID: plan.nodeUUID, requested: plan.charge, available: available)
                }
                let saved = Saved(plan: plan, receipt: nil)
                let date = ISO8601DateFormatter().string(from: now)
                try connection.run("""
                    INSERT INTO cluster_ephemeral_runs (
                        operation_uuid, project_uuid, node_uuid, service_name, scope_sha256, manifest_sha256, node_plan_sha256,
                        execution_options_sha256, image_descriptor_digest, confirmation_sha256, authority_sha256,
                        certificate_generation, subject_id, planned_at_ms, confirmed_at_ms
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, bindings: [.text(Self.key(plan.operationUUID)), .text(Self.key(plan.assignment.projectUUID)),
                        .text(Self.key(plan.nodeUUID)), .text(plan.serviceName), .text(confirmation), .text(plan.assignment.manifestSHA256),
                        .text(plan.nodePlanSHA256), .text(plan.capabilitySHA256), .text(plan.imageDescriptorDigest), .text(confirmation),
                        .text(authority.authoritySHA256), .int64(authority.authorityGeneration), .text(plan.authority.subject), .int64(stamp), .int64(stamp)])
                try connection.run("""
                    INSERT INTO operation_ledger (
                        id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted
                    ) VALUES (?, ?, ?, 'cluster.control.run', 'recorded', ?, ?, ?)
                    """, bindings: [.text(Self.ledgerID(plan.operationUUID)), .text(date), .text(date), .text(Self.key(plan.operationUUID)),
                        .text(confirmation), .text(try Self.encode(saved))])
                let context = ClusterOperationContext(clusterOperationUUID: plan.operationUUID)
                let placement = try EventLedger.clusterRecord(
                    .placementDecided, operation: context, nodeUUID: plan.nodeUUID, timestamp: now
                )
                try EventLedger.insert(placement.redacted(), on: connection)
                return saved
            }
        }
    }

    package func requireRunnable(_ plan: ClusterControlRunPlan, authority: ClusterWorkerRemovalAuthority, now: Date = Date()) throws {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                let stored = try Self.read(project: plan.assignment.projectUUID, confirmation: plan.sha256(), on: connection)
                guard stored?.plan == plan else { throw ClusterAssignmentStateError.conflictingReplay }
                try Self.requireOperator(plan, authority: authority, on: connection)
                try Self.requireRunnable(plan, authority: authority, now: Self.milliseconds(now), on: connection)
            }
        }
    }

    package func finish(
        _ plan: ClusterControlRunPlan, receipt: ClusterWorkerRunJournal.Receipt,
        authority: ClusterWorkerRemovalAuthority, now: Date = Date()
    ) throws -> Saved {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.finish(plan, receipt: receipt, authority: authority, now: now, on: connection)
            }
        }
    }

    static func finishLocal(
        _ intent: ClusterWorkerRunIntent, receipt: ClusterWorkerRunJournal.Receipt,
        authority: ClusterWorkerRemovalAuthority, now: Date, on connection: SQLiteConnection
    ) throws {
        guard let saved = try read(project: intent.assignment.projectUUID, confirmation: intent.confirmationSHA256, on: connection),
              saved.plan.nodeUUID == authority.controlNodeUUID, try saved.plan.workerIntent() == intent else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        _ = try finish(saved.plan, receipt: receipt, authority: authority, now: now, on: connection)
    }

    private static func finish(
        _ plan: ClusterControlRunPlan, receipt: ClusterWorkerRunJournal.Receipt,
        authority: ClusterWorkerRemovalAuthority, now: Date, on connection: SQLiteConnection
    ) throws -> Saved {
        try validate(receipt, for: plan)
        let stamp = milliseconds(now)
        let saved = try read(project: plan.assignment.projectUUID, confirmation: plan.sha256(), on: connection)
        guard let saved, saved.plan == plan else { throw ClusterAssignmentStateError.conflictingReplay }
        try requireOperator(plan, authority: authority, on: connection)
        if let earlier = saved.receipt {
            guard earlier == receipt else { throw ClusterAssignmentStateError.conflictingReplay }
            return saved
        }
        try requireRunnable(plan, authority: authority, now: stamp, on: connection)
        return try recordReceipt(plan, receipt: receipt, now: now, on: connection)
    }

    private static func recordReceipt(
        _ plan: ClusterControlRunPlan, receipt: ClusterWorkerRunJournal.Receipt, now: Date, on connection: SQLiteConnection
    ) throws -> Saved {
        let stamp = milliseconds(now)
        let finished = Saved(plan: plan, receipt: receipt)
        let rows = try connection.query(
            "SELECT confirmed_at_ms FROM cluster_ephemeral_runs WHERE operation_uuid = ? AND finished_at_ms IS NULL",
            bindings: [.text(key(plan.operationUUID))]
        )
        guard rows.count == 1, let confirmed = rows[0][0].flatMap(Int64.init), confirmed >= 0, confirmed <= stamp else {
            throw ClusterAssignmentStateError.conflictingReplay
        }
        try connection.run("UPDATE cluster_ephemeral_runs SET terminal_status = ?, finished_at_ms = ? WHERE operation_uuid = ? AND finished_at_ms IS NULL",
            bindings: [.text(receipt.succeeded ? "executed" : "failed"), .int64(stamp), .text(key(plan.operationUUID))])
        guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.conflictingReplay }
        try connection.run("UPDATE operation_ledger SET payload_json_redacted = ?, updated_at = ? WHERE id = ?",
            bindings: [.text(try encode(finished)), .text(ISO8601DateFormatter().string(from: now)), .text(ledgerID(plan.operationUUID))])
        guard try connection.query("SELECT changes()") == [["1"]] else { throw ClusterAssignmentStateError.conflictingReplay }
        if receipt.succeeded {
            try EventLedger.insertAssignmentCompletion(operation: plan.operationUUID, node: plan.nodeUUID,
                timestamp: now, latencyMilliseconds: UInt64(stamp - confirmed), on: connection)
        }
        return finished
    }

    package func runRemovalReferences(
        _ removal: ClusterWorkerRemovalIntent, now: Date = Date()
    ) throws -> [ClusterRunRemovalProof.Reference]? {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try ClusterWorkerRemovalRepository.removal(for: removal.workerUUID, on: connection) == removal else {
                    throw ClusterWorkerRemovalError.staleAuthority
                }
                if let saved = try Self.readRunRemovalReferences(removal, on: connection) { return saved }
                let refs = try connection.query("""
                    SELECT run.project_uuid, run.operation_uuid, run.confirmation_sha256
                    FROM cluster_ephemeral_runs run
                    JOIN operation_ledger ledger ON ledger.id = 'cluster-control-run:' || run.operation_uuid
                    WHERE run.node_uuid = ? AND run.confirmed_at_ms IS NOT NULL AND run.finished_at_ms IS NULL
                    ORDER BY run.operation_uuid LIMIT ?
                    """, bindings: [.text(Self.key(removal.workerUUID)), .int(RuntimeInventoryLimits.maximumContainers)]).map { row in
                    guard let project = row[0].flatMap(UUID.init(uuidString:)), let operation = row[1].flatMap(UUID.init(uuidString:)),
                          let confirmation = row[2] else { throw ClusterWorkerRemovalError.invalidRecord }
                    guard let saved = try Self.read(project: project, confirmation: confirmation, on: connection),
                          saved.plan.operationUUID == operation, saved.plan.nodeUUID == removal.workerUUID else {
                        throw ClusterWorkerRemovalError.invalidRecord
                    }
                    return Self.removalReference(saved.plan, confirmation: confirmation)
                }
                guard !refs.isEmpty else { return nil }
                try ClusterRunRemovalProof.requireSortedReferences(refs)
                let stamp = ISO8601DateFormatter().string(from: now)
                let payload = try ControlPlaneCanonicalJSON.encode(refs)
                try connection.run("""
                    INSERT INTO operation_ledger (id, created_at, updated_at, planned_action_type, status, idempotency_key, plan_hash, payload_json_redacted)
                    VALUES (?, ?, ?, 'cluster.control.run-removal', 'recorded', ?, ?, ?)
                    """, bindings: [.text(Self.runRemovalID(removal)), .text(stamp), .text(stamp), .text(Self.key(removal.id)),
                        .text(try removal.proofSHA256()), .text(String(decoding: payload, as: UTF8.self))])
                return refs
            }
        }
    }

    private static func removalReference(_ plan: ClusterControlRunPlan, confirmation: String) -> ClusterRunRemovalProof.Reference {
        .init(projectUUID: plan.assignment.projectUUID, operationUUID: plan.operationUUID, confirmationSHA256: confirmation,
            nativeScope: .init(projectName: plan.projectName, serviceName: plan.serviceName, capabilitySHA256: plan.capabilitySHA256,
                dispatchDeadlineMilliseconds: plan.dispatchDeadlineMilliseconds))
    }

    private static func readRunRemovalReferences(
        _ removal: ClusterWorkerRemovalIntent, on connection: SQLiteConnection
    ) throws -> [ClusterRunRemovalProof.Reference]? {
        guard let row = try connection.query("""
            SELECT plan_hash, CASE WHEN length(CAST(payload_json_redacted AS BLOB)) <= 524288 THEN payload_json_redacted END
            FROM operation_ledger WHERE id = ?
            """, bindings: [.text(runRemovalID(removal))]).first else { return nil }
        guard row[0] == (try removal.proofSHA256()), let encoded = row[1] else { throw ClusterWorkerRemovalError.invalidRecord }
        let bytes = Data(encoded.utf8)
        let refs = try JSONDecoder().decode([ClusterRunRemovalProof.Reference].self, from: bytes)
        guard bytes == (try ControlPlaneCanonicalJSON.encode(refs)) else { throw ClusterWorkerRemovalError.invalidRecord }
        try ClusterRunRemovalProof.requireSortedReferences(refs)
        return refs
    }

    private static func runRemovalID(_ removal: ClusterWorkerRemovalIntent) -> String { "cluster-control-run-removal:\(key(removal.id))" }

    package func finishRemovedRuns(
        _ proof: ClusterRunRemovalProof, removal: ClusterWorkerRemovalIntent, authenticatedServerSHA256: String,
        now: Date = Date()
    ) throws {
        try proof.requireRemoval(removal)
        guard removal.activeLeaves?.serverSHA256 == authenticatedServerSHA256
              || removal.rotation?.leaves.serverSHA256 == authenticatedServerSHA256 else {
            throw ClusterWorkerRemovalError.workerDenied
        }
        try store.withValidatedConnection { connection in
            try connection.transaction {
                guard try ClusterWorkerRemovalRepository.removal(for: removal.workerUUID, on: connection) == removal,
                      let current = try ClusterWorkerRemovalRepository.controlAuthority(connection),
                      current.clusterUUID == removal.clusterUUID, current.controlNodeUUID == removal.controlNodeUUID,
                      current.authorityGeneration == removal.authorityGeneration, current.authoritySHA256 == removal.authoritySHA256 else {
                    throw ClusterWorkerRemovalError.staleAuthority
                }
                try proof.requireRequestedRuns(Self.readRunRemovalReferences(removal, on: connection) ?? [])
                for item in proof.runs {
                    let reference = item.reference
                    guard let saved = try Self.read(project: reference.projectUUID, confirmation: reference.confirmationSHA256, on: connection),
                          saved.plan.operationUUID == reference.operationUUID, saved.plan.nodeUUID == removal.workerUUID,
                          saved.plan.authority.matchesStatusAuthority(current), saved.plan.authority.membershipEpoch <= removal.previousEpoch,
                          reference.nativeScope == nil || Self.removalReference(saved.plan, confirmation: reference.confirmationSHA256) == reference else {
                        throw ClusterWorkerRemovalError.invalidRecord
                    }
                    try Self.validate(item.receipt, for: saved.plan)
                    if let existing = saved.receipt {
                        guard existing == item.receipt else { throw ClusterAssignmentStateError.conflictingReplay }
                    } else {
                        _ = try Self.recordReceipt(saved.plan, receipt: item.receipt, now: now, on: connection)
                    }
                }
            }
        }
    }

    private static func requireOperator(
        _ plan: ClusterControlRunPlan, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws {
        try ClusterInitialUpJournal.requireAuthority(authority, on: connection)
        guard plan.authority.matches(authority), plan.operatorGeneration > 0 else { throw ClusterAssignmentStateError.invalidAuthority }
        try ClusterInitialUpJournal.requireCurrentOperator(plan.authority.subject, generation: plan.operatorGeneration, on: connection)
    }

    package func requireFreshRunProject(_ project: UUID, authority: ClusterWorkerRemovalAuthority) throws {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try ClusterInitialUpJournal.requireAuthority(authority, on: connection)
                try Self.requireFreshRunProject(project, on: connection)
            }
        }
    }

    private static func requireFreshRunProject(_ project: UUID, on connection: SQLiteConnection) throws {
        let projectKey = SQLiteValue.text(key(project))
        guard try connection.query("""
            SELECT 1 FROM projects WHERE resource_uuid = ?
            UNION ALL
            SELECT 1 FROM cluster_operation_groups WHERE project_uuid = ?
            UNION ALL
            SELECT 1 FROM cluster_accepted_assignments WHERE project_uuid = ?
            """, bindings: [projectKey, projectKey, projectKey]).isEmpty else {
            throw ClusterAssignmentStateError.staleAssignment
        }
    }

    private static func requireRunnable(
        _ plan: ClusterControlRunPlan, authority: ClusterWorkerRemovalAuthority, now: Int64, on connection: SQLiteConnection
    ) throws {
        if plan.nodeUUID != authority.controlNodeUUID {
            guard let server = plan.serverSHA256 else { throw ClusterAssignmentStateError.invalidAuthority }
            try ClusterWorkerRemovalRepository.requireActiveWorker(plan.nodeUUID, authority: authority,
                presentedLeaf: .server(server), nowMilliseconds: now, on: connection)
        }
        if plan.fresh == true {
            try requireFreshRunProject(plan.assignment.projectUUID, on: connection)
            return
        }
        if plan.nodeUUID == authority.controlNodeUUID {
            _ = try requireLocalAssignment(plan.assignment, operation: plan.baseOperationUUID,
                authority: authority, manifestPath: plan.authority.controlManifestPath, on: connection)
            return
        }
        guard let status = try ClusterInitialUpJournal.projectStatus(project: plan.assignment.projectUUID, authority: authority, on: connection),
              ["up", "start"].contains(status.operationKind), let node = status.nodes[plan.nodeUUID], node.operation == plan.baseOperationUUID,
              node.binding == plan.assignment, node.outcome == .executed else {
            throw ClusterAssignmentStateError.staleAssignment
        }
    }

    package func localAssignment(
        _ binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority, manifestPath: String
    ) throws -> ClusterAcceptedAssignment {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireLocalAssignment(binding, operation: operation, authority: authority, manifestPath: manifestPath, on: connection)
            }
        }
    }

    private static func requireLocalAssignment(
        _ binding: ClusterAssignmentBinding, operation: UUID, authority: ClusterWorkerRemovalAuthority,
        manifestPath: String?, on connection: SQLiteConnection
    ) throws -> ClusterAcceptedAssignment {
        try ClusterInitialUpJournal.requireAuthority(authority, on: connection)
        let local = authority.controlNodeUUID
        guard let status = try ClusterInitialUpJournal.projectStatus(project: binding.projectUUID, authority: authority, on: connection),
              ["up", "start"].contains(status.operationKind), status.operation == operation,
              let node = status.nodes[local], node.binding == binding, node.outcome == .executed,
              let current = try ClusterInitialUpJournal.lifecycleTail(project: binding.projectUUID, authority: authority, on: connection)?.teardownBase,
              current.operationUUID == operation, current.options.matches(authority),
              let savedPath = current.options.controlManifestPath, savedPath == manifestPath else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return ClusterAcceptedAssignment(binding: binding, inputs: status.inputs, nodeUUID: local,
            controlNodeUUID: local, clusterOperationUUID: operation)
    }

    static func requireLocalExecution(
        _ intent: ClusterWorkerRunIntent, assignment: ClusterAcceptedAssignment?, authority: ClusterWorkerRemovalAuthority,
        on connection: SQLiteConnection
    ) throws {
        guard intent.nodeUUID == authority.controlNodeUUID,
              let saved = try read(project: intent.assignment.projectUUID, confirmation: intent.confirmationSHA256, on: connection),
              try saved.plan.workerIntent() == intent else { throw ClusterAssignmentStateError.invalidAuthority }
        try requireOperator(saved.plan, authority: authority, on: connection)
        if intent.fresh == true {
            guard assignment == nil else { throw ClusterAssignmentStateError.invalidBinding }
            try requireFreshRunProject(intent.assignment.projectUUID, on: connection)
        } else {
            guard try requireLocalAssignment(intent.assignment, operation: intent.baseOperationUUID, authority: authority,
                manifestPath: saved.plan.authority.controlManifestPath, on: connection) == assignment else {
                throw ClusterAssignmentStateError.invalidAuthority
            }
        }
    }

    private static func read(project: UUID, confirmation: String, on connection: SQLiteConnection) throws -> Saved? {
        let row = try connection.query("""
            SELECT run.operation_uuid, run.terminal_status, run.finished_at_ms, ledger.planned_action_type, ledger.idempotency_key, ledger.plan_hash,
                CASE WHEN length(CAST(ledger.payload_json_redacted AS BLOB)) <= 802816 THEN ledger.payload_json_redacted END
            FROM cluster_ephemeral_runs run LEFT JOIN operation_ledger ledger ON ledger.id = 'cluster-control-run:' || run.operation_uuid
            WHERE run.project_uuid = ? AND run.confirmation_sha256 = ?
            """, bindings: [.text(key(project)), .text(confirmation)]).first
        guard let row else { return nil }
        guard row[3] == "cluster.control.run", row[4] == row[0], row[5] == confirmation,
              let payload = row[6] else { throw ClusterAssignmentStateError.conflictingReplay }
        let saved = try JSONDecoder().decode(Saved.self, from: Data(payload.utf8))
        guard try encode(saved) == payload, try saved.plan.sha256() == confirmation,
              saved.plan.assignment.projectUUID == project, key(saved.plan.operationUUID) == row[0] else {
            throw ClusterAssignmentStateError.conflictingReplay
        }
        if let receipt = saved.receipt {
            try validate(receipt, for: saved.plan)
            guard row[1] == (receipt.succeeded ? "executed" : "failed"), row[2] != nil else {
                throw ClusterAssignmentStateError.conflictingReplay
            }
        } else if row[1] != nil || row[2] != nil {
            throw ClusterAssignmentStateError.conflictingReplay
        }
        return saved
    }

    private static func validate(_ receipt: ClusterWorkerRunJournal.Receipt, for plan: ClusterControlRunPlan) throws {
        guard receipt.finishedAtMilliseconds > 0, receipt.absenceSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        if let exit = receipt.exit {
            guard exit.isValid, exit.runtimeInstanceID != plan.ownership.resourceUUID,
                  exit.initExit.operationID == key(plan.operationUUID) else { throw ClusterAssignmentStateError.invalidBinding }
        }
    }

    private static func encode(_ saved: Saved) throws -> String {
        let bytes = try ControlPlaneCanonicalJSON.encode(saved)
        guard bytes.count <= 802_816 else { throw ClusterAssignmentStateError.invalidBinding }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func key(_ id: UUID) -> String { id.uuidString.lowercased() }
    private static func ledgerID(_ id: UUID) -> String { "cluster-control-run:\(key(id))" }
    private static func milliseconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1_000) }
}
