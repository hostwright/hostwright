import Crypto
import Foundation
import HostwrightControlPlane

extension ClusterInitialUpJournal {
    package struct RestartPlan: Codable, Equatable, Sendable {
        package let projectUUID: UUID
        package let operationUUID: UUID
        package let previousOperationUUID: UUID
        package let previousPlanSHA256: String
        package let stopOperationUUID: UUID
        package let stopPlanSHA256: String
        package let startOperationUUID: UUID
        package let scheduleSHA256: String
        package let options: Options
        package let operatorGeneration: Int
        package let stoppedNodes: [RetainedStartPlan.Node]

        package init(
            projectUUID: UUID, operationUUID: UUID, previousOperationUUID: UUID, previousPlanSHA256: String,
            stopOperationUUID: UUID, stopPlanSHA256: String, startOperationUUID: UUID, scheduleSHA256: String,
            options: Options, operatorGeneration: Int, stoppedNodes: [RetainedStartPlan.Node]
        ) {
            self.projectUUID = projectUUID
            self.operationUUID = operationUUID
            self.previousOperationUUID = previousOperationUUID
            self.previousPlanSHA256 = previousPlanSHA256
            self.stopOperationUUID = stopOperationUUID
            self.stopPlanSHA256 = stopPlanSHA256
            self.startOperationUUID = startOperationUUID
            self.scheduleSHA256 = scheduleSHA256
            self.options = options
            self.operatorGeneration = operatorGeneration
            self.stoppedNodes = stoppedNodes.sorted { $0.nodeUUID.uuidString < $1.nodeUUID.uuidString }
        }

        package func sha256() throws -> String {
            let bytes = Data("hostwright.cluster.restart.v1\n".utf8) + (try ControlPlaneCanonicalJSON.encode(self))
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    package struct Restart: Equatable, Sendable {
        package let plan: RestartPlan
        package let completed: Bool
    }

    package func loadRestart(project: UUID, confirmation: String, authority: ClusterWorkerRemovalAuthority) throws -> Restart? {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                guard let restart = try Self.readRestart(project: project, confirmation: confirmation, on: connection) else { return nil }
                try Self.requireRestartOperator(restart.plan, authority: authority, on: connection)
                if restart.completed {
                    guard let start = try Self.readRetainedStart(project: project, after: restart.plan.stopOperationUUID, on: connection),
                          Self.matchesRestartStart(restart.plan, start: start.plan),
                          start.completedNodes.count == restart.plan.stoppedNodes.count else { throw ClusterAssignmentStateError.invalidBinding }
                }
                return restart
            }
        }
    }

    package func hasActiveRestart(project: UUID, authority: ClusterWorkerRemovalAuthority) throws -> Bool {
        try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                return try Self.readRestart(project: project, on: connection) != nil
            }
        }
    }

    package func finishRestart(_ plan: RestartPlan, authority: ClusterWorkerRemovalAuthority) throws -> Restart {
        try store.withValidatedConnection { connection in
            try connection.transaction {
                try Self.requireAuthority(authority, on: connection)
                try Self.requireRestartOperator(plan, authority: authority, on: connection)
                guard let saved = try Self.readRestart(project: plan.projectUUID, confirmation: plan.sha256(), on: connection),
                      saved.plan == plan else { throw ClusterAssignmentStateError.staleAssignment }
                if saved.completed { return saved }
                guard let tail = try Self.lifecycleTail(project: plan.projectUUID, authority: authority, on: connection),
                      let started = tail.start, Self.matchesRestartStart(plan, start: started.plan),
                      started.completedNodes.count == plan.stoppedNodes.count else { throw ClusterAssignmentStateError.staleAssignment }
                try connection.run("""
                    UPDATE cluster_operation_groups SET execution_options_json = '{"completed":true}'
                    WHERE cluster_operation_uuid = ?
                    """, bindings: [Self.key(plan.operationUUID)])
                return Restart(plan: plan, completed: true)
            }
        }
    }

    static func prepareRestartStop(
        _ restart: RestartPlan?, previous: Entry, operation: UUID, planSHA256: String, options: Options,
        assignments: [UUID: ClusterAssignmentBinding], leaves: [UUID: String], scheduleSHA256: String,
        operatorGeneration: Int?, kind: TeardownKind, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws -> Bool {
        let active = try readRestart(project: previous.projectUUID, on: connection)
        guard let restart else {
            guard active == nil else { throw ClusterAssignmentStateError.conflictingReplay }
            return false
        }
        let nodes = restart.stoppedNodes
        guard kind == .stop, restart.projectUUID == previous.projectUUID,
              restart.previousOperationUUID == previous.operationUUID, restart.previousPlanSHA256 == previous.planSHA256,
              restart.stopOperationUUID == operation, restart.stopPlanSHA256 == planSHA256, restart.scheduleSHA256 == scheduleSHA256,
              restart.options == options, restart.operatorGeneration == operatorGeneration,
              Set([restart.operationUUID, restart.previousOperationUUID, restart.stopOperationUUID, restart.startOperationUUID]).count == 4,
              nodes.count == assignments.count, Set(nodes.map(\.nodeUUID)) == Set(assignments.keys),
              nodes.allSatisfy({ assignments[$0.nodeUUID] == $0.binding && leaves[$0.nodeUUID] == $0.serverSHA256 }) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        try requireRestartOperator(restart, authority: authority, on: connection)
        if let active {
            guard active.plan == restart else { throw ClusterAssignmentStateError.conflictingReplay }
            return false
        }
        return true
    }

    static func persistRestart(_ plan: RestartPlan, inputs: ClusterAssignmentRecoveryInputs, on connection: SQLiteConnection) throws {
        guard try connection.query("SELECT 1 FROM cluster_operation_groups WHERE cluster_operation_uuid = ?",
                                   bindings: [key(plan.startOperationUUID)]).isEmpty else { throw ClusterAssignmentStateError.conflictingReplay }
        try connection.run("""
            INSERT INTO cluster_operation_groups (cluster_operation_uuid, project_uuid, cluster_plan_sha256, direction, lifecycle_command,
                canonical_manifest, placement_map_json, execution_options_json, node_outcomes_json)
            VALUES (?, ?, ?, 'start', 'restart', ?, ?, '{"completed":false}', ?)
            """, bindings: [key(plan.operationUUID), key(plan.projectUUID), .text(try plan.sha256()),
                .text(inputs.canonicalManifest), .text(inputs.canonicalPlacementMapJSON), .text(try encode(plan))])
    }

    static func requireRestartStart(
        _ restartOperation: UUID?, start: RetainedStartPlan, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection
    ) throws {
        let active = try readRestart(project: start.projectUUID, on: connection)
        guard let restartOperation else {
            guard active == nil else { throw ClusterAssignmentStateError.conflictingReplay }
            return
        }
        guard let restart = active?.plan, restart.operationUUID == restartOperation,
              start.options.matches(authority), matchesRestartStart(restart, start: start) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        try requireRestartOperator(restart, authority: authority, on: connection)
    }

    static func readRestart(project: UUID, confirmation: String? = nil, on connection: SQLiteConnection) throws -> Restart? {
        let filter = confirmation.map { _ in "cluster_plan_sha256 = ?" } ?? "json_type(execution_options_json, '$.completed') IS NOT 'true'"
        let rows = try connection.query("""
            SELECT cluster_operation_uuid, cluster_plan_sha256, json_type(execution_options_json, '$.completed'), node_outcomes_json
            FROM cluster_operation_groups WHERE project_uuid = ? AND direction = 'start' AND lifecycle_command = 'restart' AND \(filter)
            LIMIT 2
            """, bindings: [key(project)] + (confirmation.map { [.text($0)] } ?? []))
        guard let row = rows.first else { return nil }
        guard rows.count == 1, let operation = uuid(row[0]), let digest = row[1], let progress = row[2],
              ["false", "true"].contains(progress), let json = row[3] else { throw ClusterAssignmentStateError.invalidBinding }
        let plan = try JSONDecoder().decode(RestartPlan.self, from: Data(json.utf8))
        guard plan.projectUUID == project, plan.operationUUID == operation, try plan.sha256() == digest else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return Restart(plan: plan, completed: progress == "true")
    }

    private static func matchesRestartStart(_ restart: RestartPlan, start: RetainedStartPlan) -> Bool {
        restart.projectUUID == start.projectUUID && restart.startOperationUUID == start.operationUUID &&
            restart.stopOperationUUID == start.teardownOperationUUID && restart.stopPlanSHA256 == start.teardownPlanSHA256 &&
            restart.previousOperationUUID == start.previousOperationUUID && restart.scheduleSHA256 == start.teardownScheduleSHA256 &&
            start.teardownKind == .stop && restart.operatorGeneration == start.operatorGeneration &&
            start.options.subject == restart.options.subject && start.options.timeoutSeconds == restart.options.timeoutSeconds &&
            start.options.parallelism == restart.options.parallelism && start.options.controlManifestPath == restart.options.controlManifestPath &&
            start.nodes.count == restart.stoppedNodes.count &&
            zip(start.nodes, restart.stoppedNodes).allSatisfy { $0.nodeUUID == $1.nodeUUID && $0.serverSHA256 == $1.serverSHA256 }
    }

    private static func requireRestartOperator(_ plan: RestartPlan, authority: ClusterWorkerRemovalAuthority, on connection: SQLiteConnection) throws {
        guard plan.operatorGeneration > 0, plan.options.matches(authority),
              plan.options.recoveryAuthorization == nil, plan.options.delegatedImageTrust == nil else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        try requireCurrentOperator(plan.options.subject, generation: plan.operatorGeneration, on: connection)
    }
}
