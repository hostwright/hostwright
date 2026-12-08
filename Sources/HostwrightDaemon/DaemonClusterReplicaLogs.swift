import CryptoKit
import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

struct DaemonClusterReplicaLogAudit: Sendable {
    enum Phase: String {
        case issued, accepted, succeeded, refused, failed

        init(_ read: ClusterReplicaLogRead) {
            switch read {
            case .tail: self = .succeeded
            case .exactRedactionUnavailable: self = .refused
            }
        }
    }

    private let operation: String
    private let request: String
    private let target: String
    private let planRef: String
    private let digest: String

    init(_ query: ClusterWorkerReplicaLogsQuery) throws {
        guard query.target.targets.count == 1, let replica = query.target.targets.first else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        operation = query.target.operationUUID.uuidString.lowercased()
        request = query.target.requestUUID.uuidString.lowercased()
        target = "cluster.node.\(replica.nodeUUID.uuidString.lowercased()).placement.\(replica.placementID.uuidString.lowercased())"
        planRef = "sha256:\(query.target.binding.nodePlanSHA256)"
        digest = "sha256:" + SHA256.hash(data: try ControlPlaneCanonicalJSON.encode(query)).map { String(format: "%02x", $0) }.joined()
    }

    func record(_ phase: Phase, subject: String, using audit: any ControlSecurityAuditRecording) throws {
        try audit.record(ControlSecurityAuditEvent(subjectID: subject, requestID: request, target: target, action: .operation,
            outcome: phase.rawValue, reasonCode: "cluster.logs.\(phase.rawValue)", planRef: planRef,
            operationRef: operation, payloadDigest: digest, deduplicationKey: "cluster:logs:\(request):\(phase.rawValue)"))
    }
}

struct DaemonClusterReplicaLogs: Sendable {
    private struct Selection: Sendable {
        let authority: ClusterWorkerRemovalAuthority
        let status: ClusterInitialUpJournal.ProjectStatus
        let assignment: ClusterInitialUpJournal.ProjectStatus.Node
        let target: ClusterDependencyTarget
    }

    private struct Page: Encodable {
        let projectUUID: UUID
        let placementID: UUID
        let nodeUUID: UUID
        let operationUUID: UUID
        let requestUUID: UUID
        let lineLimit: Int
        let truncated: Bool
        let text: String
    }

    private let store: SQLiteStateStore
    private let journal: ClusterInitialUpJournal
    private let dispatch: DaemonClusterWorkerLifecycleDispatch
    private let authorization: DaemonClusterInitialUpAuthorization
    private let audit: any ControlSecurityAuditRecording
    private let controlReadiness: ClusterAssignedReadinessCollection?

    init(
        store: SQLiteStateStore, links: DaemonClusterControlLinks,
        authorization: DaemonClusterInitialUpAuthorization, audit: any ControlSecurityAuditRecording,
        controlRuntime: (@Sendable (RuntimeProviderID) throws -> any RuntimeAdapter)? = nil
    ) {
        self.store = store
        journal = ClusterInitialUpJournal(store: store)
        dispatch = DaemonClusterWorkerLifecycleDispatch(repository: ClusterWorkerRemovalRepository(store: store), links: links)
        self.authorization = authorization
        self.audit = audit
        controlReadiness = controlRuntime.map { ClusterAssignedReadinessCollection(store: store, runtime: $0) }
    }

    func scope(_ options: ClusterReplicaLogOptions) throws -> CLIControlAuthorizationScope {
        let selected = try select(options)
        return .init(projectIdentifier: selected.target.projectUUID.uuidString.lowercased(),
                     resourceIdentifier: selected.target.placementID.uuidString.lowercased())
    }

    func read(_ options: ClusterReplicaLogOptions, caller: ClusterLifecycleCaller) async throws -> CLIRunResult {
        let selected = try select(options)
        let target = selected.target
        let authorize = try authorization.replicaLogsFence(options, project: target.projectUUID, placement: target.placementID, caller: caller)
        try authorize()
        guard ["up", "start"].contains(selected.status.operationKind), selected.assignment.outcome == .executed else {
            throw HostwrightDiagnostic(code: .daemonUnavailable, message: "This replica has no verified current assignment.")
        }
        let query = ClusterWorkerReplicaLogsQuery(target: .init(targetNodeUUID: target.nodeUUID,
            operationUUID: selected.assignment.operation, binding: selected.assignment.binding, targets: [target]), lineLimit: options.tail)
        let entry = try DaemonClusterReplicaLogAudit(query)
        let subject = caller.actor.identifier
        let requireBinding: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try authorize()
            guard try journal.projectStatus(project: target.projectUUID, authority: selected.authority) == selected.status else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }

        let logs: ClusterReplicaLogRead
        if target.nodeUUID == selected.authority.controlNodeUUID {
            guard let controlReadiness else {
                throw HostwrightDiagnostic(code: .daemonUnavailable, message: "Control replica log collection is unavailable.")
            }
            try requireBinding()
            try entry.record(.issued, subject: subject, using: audit)
            do {
                logs = try await controlReadiness.controlReplicaLogs(target, expected: selected.status, lineLimit: options.tail,
                    authority: selected.authority, authorize: requireBinding)
                try requireBinding()
                try entry.record(.init(logs), subject: subject, using: audit)
            } catch {
                try entry.record(.failed, subject: subject, using: audit)
                throw error
            }
        } else {
            logs = try await readWorker(query, selected: selected, entry: entry, subject: subject, requireBinding: requireBinding)
        }

        try requireBinding()
        guard case .tail(let tail) = logs else {
            throw HostwrightDiagnostic(code: .runtimeUnavailable, message: "This replica requires exact secret redaction for its logs.")
        }
        if options.output == .json {
            let page = Page(projectUUID: target.projectUUID, placementID: target.placementID, nodeUUID: target.nodeUUID,
                operationUUID: selected.assignment.operation, requestUUID: query.target.requestUUID, lineLimit: tail.lineLimit,
                truncated: tail.truncated, text: tail.text)
            return CLIRunResult(standardOutput: String(decoding: try ControlPlaneCanonicalJSON.encode(page), as: UTF8.self) + "\n")
        }
        return CLIRunResult(standardOutput: tail.text + (tail.truncated ? "\nOutput truncated.\n" : ""))
    }

    private func readWorker(
        _ query: ClusterWorkerReplicaLogsQuery, selected: Selection, entry: DaemonClusterReplicaLogAudit,
        subject: String, requireBinding: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterReplicaLogRead {
        let link = try dispatch.currentLink(node: selected.target.nodeUUID, authority: selected.authority)
        let requireWorker: @Sendable () throws -> Void = {
            try requireBinding()
            try dispatch.repository.requireActiveWorker(selected.target.nodeUUID, authority: selected.authority,
                presentedLeaf: .server(link.session.worker.certificateSHA256))
        }
        let requireLink: @Sendable () throws -> Void = {
            try requireWorker()
            guard dispatch.links.areCurrent([link]) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
        }

        try requireLink()
        try entry.record(.issued, subject: subject, using: audit)
        do {
            let logs = try await link.session.readReplicaLogs(query, timeout: .seconds(15), authorize: requireLink)
            guard try dispatch.links.recordIfCurrent(link, requiring: [link], {
                try requireWorker()
                try entry.record(.init(logs), subject: subject, using: audit)
            }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            try requireLink()
            return logs
        } catch {
            try entry.record(.failed, subject: subject, using: audit)
            throw error
        }

    }

    private func select(_ options: ClusterReplicaLogOptions) throws -> Selection {
        let unavailable = HostwrightDiagnostic(code: .daemonUnavailable, message: "No current cluster assignment matched the requested replica.")
        let project: UUID
        if let uuid = UUID(uuidString: options.project) {
            project = uuid
        } else {
            let stateID = "project-\(options.project)"
            var identifier = HostwrightResourceUUID.legacy(kind: "project", identifier: stateID)
            do { identifier = try store.desiredStates.loadProject(id: stateID).resourceUUID }
            catch StateStoreError.notFound {}
            guard let uuid = UUID(uuidString: identifier) else { throw unavailable }
            project = uuid
        }
        guard let authority = try dispatch.repository.controlAuthority(),
              let status = try journal.projectStatus(project: project, authority: authority) else { throw unavailable }
        let placements = try ClusterSupersededStopPlan.placementMap(status.inputs, project: project)
        guard let replica = placements.replicas.first(where: { $0.serviceName == options.service && $0.replicaIndex == options.replica }),
              let assignment = status.nodes[replica.nodeUUID],
              let placement = UUID(uuidString: replica.placementID(projectUUID: project)) else { throw unavailable }
        let target = try ClusterDependencyTarget(projectUUID: project, nodeUUID: replica.nodeUUID, placementID: placement,
            placementEpoch: replica.epoch, assignmentGeneration: assignment.binding.generation)
        return Selection(authority: authority, status: status, assignment: assignment, target: target)
    }

    static func workerRead(
        _ query: ClusterWorkerReplicaLogsQuery, authority: ClusterWorkerAssignmentAuthority,
        collector: ClusterAssignedReadinessCollection, audit: any ControlSecurityAuditRecording, authorize: () throws -> Void
    ) async throws -> ClusterReplicaLogRead {
        guard let replica = query.target.targets.first else { throw ClusterEnrolledLinkError.invalidHandshake }
        let entry = try DaemonClusterReplicaLogAudit(query)
        let subject = authority.controlNodeUUID.uuidString.lowercased()
        try authorize()
        try entry.record(.accepted, subject: subject, using: audit)
        let read: ClusterReplicaLogRead
        do {
            read = try await collector.replicaLogs(replica, binding: query.target.binding, operationUUID: query.target.operationUUID,
                                                  lineLimit: query.lineLimit, authority: authority, authorize: authorize)
            try authorize()
            try entry.record(.init(read), subject: subject, using: audit)
            try authorize()
        } catch {
            try entry.record(.failed, subject: subject, using: audit)
            throw error
        }
        return read
    }
}
