import Foundation
import HostwrightCLI
import HostwrightCommandTransport
import HostwrightControlPlane
import HostwrightControlTransport
import HostwrightCore
import HostwrightScheduler

extension DesktopControlAPIClient {
    struct ClusterNodePage: Decodable, Sendable {
        let kind: String
        let nodes: [DesktopClusterNode]
        let nextName: String?
    }

    static let maximumClusterRosterEntries = 4_096

    func clusterNodes(after: String? = nil, cancellation: PersistentControlRequestCancellation) throws -> ClusterNodePage {
        let reply = try clusterCLI(
            ClusterNodePage.self, arguments: ["node", "list"] + (after.map { ["--after", $0] } ?? []) + ["--json"],
            operation: "node.list", scope: .init(projectIdentifier: nil, resourceIdentifier: nil), mutating: false,
            cancellation: cancellation
        )
        let names = reply.nodes.map(\.name)
        guard reply.kind == "node.list", reply.nodes.count <= 64, names == names.sorted(),
              Set(names).count == names.count, Set(reply.nodes.map(\.nodeUUID)).count == reply.nodes.count,
              after.map({ cursor in names.allSatisfy { $0 > cursor } }) ?? true,
              reply.nextName.map({ reply.nodes.count == 64 && $0 == names.last }) ?? true,
              reply.nodes.allSatisfy(Self.isValidClusterNode) else {
            throw Self.invalidClusterResponse()
        }
        return reply
    }

    func clusterPlacement(
        project: String, fromReplica: Int = 0, cancellation: PersistentControlRequestCancellation
    ) throws -> DesktopClusterProjectPlacement {
        let limit = SchedulerEngineLimits.absoluteMaxWorkloadCount
        guard (0...limit).contains(fromReplica) else { throw Self.invalidClusterResponse() }
        let requestedUUID = UUID(uuidString: project)
        guard requestedUUID != nil || project.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil else {
            throw DesktopControlFailure(code: "cluster.invalidProject", message: "Enter a project name or UUID.")
        }
        let id = requestedUUID?.uuidString.lowercased() ?? HostwrightResourceUUID.legacy(kind: "project", identifier: "project-\(project)")
        guard let projectUUID = UUID(uuidString: id) else { throw Self.invalidClusterResponse() }
        let reply = try clusterCLI(
            ClusterPlacementReply.self,
            arguments: ["status", "--cluster", "--project", id, "--from-replica", String(fromReplica), "--json"],
            operation: "status.cluster.project", scope: .init(projectIdentifier: id, resourceIdentifier: nil),
            mutating: false, cancellation: cancellation
        )
        let end = fromReplica + reply.replicas.count
        guard reply.kind == "status.cluster.project", reply.projectUUID == projectUUID,
              reply.projectName.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil,
              requestedUUID != nil || reply.projectName == project,
              reply.replicas.count <= 4, end <= limit,
              Set(reply.replicas.map(\.placementID)).count == reply.replicas.count,
              Set(reply.replicas.map(\.coordinate)).count == reply.replicas.count,
              reply.replicas.allSatisfy(Self.isValidClusterReplica),
              reply.nextReplicaOffset.map({ reply.replicas.count == 4 && $0 == end && $0 < limit }) ?? true else {
            throw Self.invalidClusterResponse()
        }
        return DesktopClusterProjectPlacement(
            projectUUID: reply.projectUUID, projectName: reply.projectName, operationUUID: reply.operationUUID,
            replicas: reply.replicas, nextReplicaOffset: reply.nextReplicaOffset
        )
    }

    func setClusterCordoned(node: UUID, cordoned: Bool, cancellation: PersistentControlRequestCancellation) throws {
        let action = cordoned ? "cordon" : "uncordon"
        let operation = "node.\(action)"
        let identifier = node.uuidString.lowercased()
        let reply = try clusterCLI(
            CordonReply.self, arguments: ["node", action, identifier, "--json"], operation: operation,
            scope: .init(projectIdentifier: nil, resourceIdentifier: identifier), mutating: true, cancellation: cancellation
        )
        guard reply.kind == operation, reply.nodeUUID == node, reply.cordoned == cordoned else { throw Self.invalidClusterResponse() }
    }

    func previewClusterDrain(node: UUID, project: UUID, cancellation: PersistentControlRequestCancellation) throws -> DesktopClusterDrainPlan {
        let reply = try clusterCLI(DrainPreview.self,
            arguments: drainArguments(node: node, project: project, mode: ["--dry-run"]),
            operation: "node.drain", scope: .init(projectIdentifier: project.uuidString.lowercased(),
                resourceIdentifier: node.uuidString.lowercased()), mutating: false, cancellation: cancellation)
        guard reply.kind == "node.drain.preview", reply.nodeUUID == node, reply.projectUUID == project else {
            throw Self.invalidClusterResponse()
        }
        guard let digest = reply.drainPlanSHA256, !reply.destinations.isEmpty else {
            throw DesktopControlFailure(code: "cluster.drainReviewUnavailable", message: "The control daemon did not return reviewable drain moves.")
        }
        let moves = reply.destinations.map(\.destination)
        guard digest.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              moves.count <= SchedulerEngineLimits.absoluteMaxWorkloadCount,
              Set(moves.map(\.coordinate)).count == moves.count,
              reply.destinations.allSatisfy({ move in
                  move.source.nodeUUID == node && move.destination.nodeUUID != node && move.source.coordinate.isValid &&
                      move.source.coordinate == move.destination.coordinate && move.source.epoch > 0 &&
                      move.destination.epoch > 0 && move.destination.epoch - 1 == move.source.epoch
              }) else { throw Self.invalidClusterResponse() }
        return DesktopClusterDrainPlan(projectUUID: project, operationUUID: reply.operationUUID,
            confirmationSHA256: digest, moves: moves)
    }

    func executeClusterDrain(
        node: UUID, plan: DesktopClusterDrainPlan, cancellation: PersistentControlRequestCancellation
    ) throws {
        let reply = try clusterCLI(DrainResult.self,
            arguments: drainArguments(node: node, project: plan.projectUUID, mode: ["--confirm-plan", plan.confirmationSHA256]),
            operation: "node.drain", scope: .init(projectIdentifier: plan.projectUUID.uuidString.lowercased(),
                resourceIdentifier: node.uuidString.lowercased()), mutating: true, cancellation: cancellation)
        let expected = Set(plan.moves.map(\.nodeUUID))
        guard reply.kind == "node.drain", reply.nodeUUID == node, reply.projectUUID == plan.projectUUID,
              reply.drainPlanSHA256 == plan.confirmationSHA256, reply.sourceStopped,
              reply.destinationsStarted.count == expected.count, Set(reply.destinationsStarted) == expected,
              let remaining = reply.remainingSourceReplicas, remaining >= 0 else { throw Self.invalidClusterResponse() }
    }

    private func drainArguments(node: UUID, project: UUID, mode: [String]) -> [String] {
        ["node", "drain", node.uuidString.lowercased(), "--project", project.uuidString.lowercased()] + mode + ["--json"]
    }

    private func clusterCLI<Reply: Decodable>(
        _ type: Reply.Type, arguments: [String], operation: String, scope: CLIControlAuthorizationScope, mutating: Bool,
        cancellation: PersistentControlRequestCancellation
    ) throws -> Reply {
        let route = try CLIControlRoute.classify(arguments: arguments).withAuthorizationScope(scope)
        guard route.transport == .persistentControlAPI, route.execution == .unary, route.operation == operation,
              route.output == .json, route.mutating == mutating else {
            throw DesktopControlFailure(code: "cluster.unsupportedRoute", message: "This cluster action is unavailable through the authenticated control endpoint.")
        }
        let request = makeRequest(
            operation: route.operation, body: route.requestBody(), timeoutMilliseconds: ControlPlaneContract.maximumUnaryDeadlineMilliseconds,
            prefix: "cluster", mutating: mutating
        )
        try Task.checkCancellation()
        let response = try checkedResponse(transport.send(request, cancellation: cancellation), for: request)
        let result = try CLIControlResultContract.result(from: response)
        do { return try JSONDecoder().decode(type, from: Data(result.standardOutput.utf8)) }
        catch { throw Self.invalidClusterResponse() }
    }

    private static func isValidClusterNode(_ node: DesktopClusterNode) -> Bool {
        node.name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,252}/) != nil &&
            ["worker", "control"].contains(node.role) && ["Ready", "NotReady", "Unknown", "VersionSkew", "Revoked"].contains(node.condition) &&
            ["current", "stale", "unavailable"].contains(node.capacityStatus) &&
            (node.lastHeartbeatAtMilliseconds.map { $0 >= 0 } ?? true)
    }

    private static func isValidClusterReplica(_ replica: DesktopClusterReplica) -> Bool {
        guard replica.coordinate.isValid, replica.assignmentGeneration > 0,
              ["pending", "executed", "failed", "unreachable", "held"].contains(replica.assignmentOutcome) else { return false }
        if let observation = replica.observation {
            return replica.assignmentOutcome == "executed" && ["observed", "last-known"].contains(replica.observationStatus) && observation.isValid
        }
        return replica.observationStatus == "unavailable"
    }

    private static func invalidClusterResponse() -> DesktopControlFailure {
        DesktopControlFailure(code: "cluster.invalidResponse", message: "The daemon returned a cluster response outside the requested scope or schema.")
    }

    private struct ClusterPlacementReply: Decodable {
        let kind: String
        let projectUUID: UUID
        let projectName: String
        let operationUUID: UUID
        let replicas: [DesktopClusterReplica]
        let nextReplicaOffset: Int?
    }

    private struct CordonReply: Decodable {
        let kind: String
        let nodeUUID: UUID
        let cordoned: Bool
    }

    private struct DrainPreview: Decodable {
        struct Direction: Decodable {
            let source: DesktopClusterDrainPlan.Move
            let destination: DesktopClusterDrainPlan.Move
        }
        let kind: String
        let nodeUUID: UUID
        let projectUUID: UUID
        let operationUUID: UUID
        let drainPlanSHA256: String?
        let destinations: [Direction]
    }

    private struct DrainResult: Decodable {
        let kind: String
        let nodeUUID: UUID
        let projectUUID: UUID
        let drainPlanSHA256: String
        let sourceStopped: Bool
        let destinationsStarted: [UUID]
        let remainingSourceReplicas: Int?
    }
}
