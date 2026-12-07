import Foundation
import HostwrightControlPlane

package struct ClusterReplicaStatusRepository: Sendable {
    private struct Cached: Codable {
        let value: ClusterReplicaObservation.Native?
        let serverSHA256: String
        let unavailableAtMilliseconds: Int64?
    }

    private let store: SQLiteStateStore

    package init(store: SQLiteStateStore) { self.store = store }

    package func record(
        _ observations: [ClusterReplicaObservation], node: UUID, serverSHA256: String,
        expected: ClusterInitialUpJournal.ProjectStatus, authority: ClusterWorkerRemovalAuthority, now: Date = Date()
    ) throws -> [ClusterReplicaObservation] {
        guard let assignment = expected.nodes[node], assignment.outcome == .executed,
              let receivedAt = ClusterNodeRepository.milliseconds(now) else { throw ClusterAssignmentStateError.staleAssignment }
        let binding = assignment.binding
        let project = binding.projectUUID
        return try store.withValidatedConnection { connection in
            try connection.transaction {
                try ClusterWorkerRemovalRepository.requireActiveWorker(node, authority: authority,
                    presentedLeaf: .server(serverSHA256), nowMilliseconds: receivedAt, on: connection)
                guard try ClusterInitialUpJournal.projectStatus(project: project, authority: authority, on: connection) == expected else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                var accepted: [ClusterReplicaObservation] = []
                for sample in observations {
                    guard sample.isValid, sample.target.projectUUID == project, sample.target.nodeUUID == node,
                          sample.target.assignmentGeneration == binding.generation else { throw ClusterAssignmentStateError.invalidBinding }
                    guard let sampledAt = sample.observation?.observedAtMilliseconds ?? sample.unavailableAtMilliseconds,
                          sampledAt >= receivedAt - ClusterDependencyFactRepository.maximumReadyAgeMilliseconds,
                          sampledAt <= receivedAt + ClusterDependencyFactRepository.maximumClockLeadMilliseconds
                    else { continue }
                    let key = sample.target.placementID.uuidString.lowercased()
                    let path = "$.\"\(key)\""
                    let cached = Cached(value: sample.observation, serverSHA256: serverSHA256,
                                        unavailableAtMilliseconds: sample.unavailableAtMilliseconds)
                    let encoded = String(decoding: try ControlPlaneCanonicalJSON.encode(cached), as: UTF8.self)
                    try connection.run("""
                        INSERT INTO cluster_received_project_status
                            (project_uuid, node_uuid, assignment_uuid, observed_at_ms, received_at_ms, observation_json)
                        VALUES (?, ?, ?, ?, ?, json_object(?, json(?)))
                        ON CONFLICT(project_uuid, node_uuid) DO UPDATE SET assignment_uuid = excluded.assignment_uuid,
                            observed_at_ms = CASE WHEN assignment_uuid != excluded.assignment_uuid THEN excluded.observed_at_ms
                                                 ELSE MAX(observed_at_ms, excluded.observed_at_ms) END,
                            received_at_ms = excluded.received_at_ms,
                            observation_json = CASE WHEN assignment_uuid = excluded.assignment_uuid
                                THEN json_set(observation_json, ?, json(?))
                                ELSE excluded.observation_json END
                        WHERE assignment_uuid != excluded.assignment_uuid
                            OR json_extract(observation_json, ?) IS NOT ?
                            OR (COALESCE(json_extract(observation_json, ?), 0) < excluded.observed_at_ms
                                AND COALESCE(json_extract(observation_json, ?), 0) <= excluded.observed_at_ms)
                        """, bindings: [
                            ClusterInitialUpJournal.key(project), ClusterInitialUpJournal.key(node),
                            ClusterInitialUpJournal.key(binding.assignmentUUID), .int64(sampledAt),
                            .int64(receivedAt), .text(key), .text(encoded), .text(path), .text(encoded),
                            .text(path + ".serverSHA256"), .text(serverSHA256), .text(path + ".unavailableAtMilliseconds"),
                            .text(path + ".value.observedAtMilliseconds")
                        ])
                    if try connection.query("SELECT changes()") == [["1"]] { accepted.append(sample) }
                }
                return accepted
            }
        }
    }

    package func lastKnown(
        _ targets: [ClusterDependencyTarget], node: UUID, expected: ClusterInitialUpJournal.ProjectStatus,
        authority: ClusterWorkerRemovalAuthority, now: Date = Date()
    ) throws -> [ClusterReplicaObservation] {
        guard let assignment = expected.nodes[node], assignment.outcome == .executed,
              let timestamp = ClusterNodeRepository.milliseconds(now) else { return [] }
        let binding = assignment.binding
        let project = binding.projectUUID
        return try store.withValidatedConnection(readOnly: true) { connection in
            try connection.transaction {
                guard try ClusterInitialUpJournal.projectStatus(project: project, authority: authority, on: connection) == expected else {
                    throw ClusterAssignmentStateError.staleAssignment
                }
                return try targets.compactMap { target in
                    guard target.projectUUID == project, target.nodeUUID == node, target.assignmentGeneration == binding.generation else {
                        throw ClusterAssignmentStateError.invalidBinding
                    }
                    let path = "$.\"\(target.placementID.uuidString.lowercased())\""
                    let rows = try connection.query("""
                        SELECT json_extract(observation_json, ?) FROM cluster_received_project_status
                        WHERE project_uuid = ? AND node_uuid = ? AND assignment_uuid = ?
                        """, bindings: [.text(path), ClusterInitialUpJournal.key(project), ClusterInitialUpJournal.key(node),
                                        ClusterInitialUpJournal.key(binding.assignmentUUID)])
                    guard let encoded = rows.first?.first ?? nil,
                          let cached = try? JSONDecoder().decode(Cached.self, from: Data(encoded.utf8)),
                          let value = cached.value else { return nil }
                    do {
                        try ClusterWorkerRemovalRepository.requireActiveWorker(node, authority: authority,
                            presentedLeaf: .server(cached.serverSHA256), nowMilliseconds: timestamp, on: connection)
                    } catch ClusterWorkerRemovalError.workerDenied {
                        return nil
                    }
                    return ClusterReplicaObservation(target: target, observation: value)
                }
            }
        }
    }
}
