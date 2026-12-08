import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightReconciler
import HostwrightState

struct DaemonClusterServiceClient: Sendable {
    final class Connection: Sendable {
        private let stream: ClusterQUICStream
        private let requireCurrent: @Sendable () throws -> Void
        private let monitor: Task<Void, Never>

        fileprivate init(stream: ClusterQUICStream, requireCurrent: @escaping @Sendable () throws -> Void) {
            self.stream = stream
            self.requireCurrent = requireCurrent
            monitor = Task {
                do {
                    while true {
                        try await Task.sleep(for: .seconds(1))
                        try requireCurrent()
                    }
                } catch {
                    stream.cancel()
                }
            }
        }

        deinit { cancel() }

        func send(_ bytes: Data) async throws {
            try check()
            try await stream.send(bytes, priority: .bulk)
        }

        func receive(minimumBytes: Int = 1, maximumBytes: Int = ClusterQUICStream.maximumChunkBytes) async throws -> Data? {
            try check()
            let bytes = try await stream.receive(minimumBytes: minimumBytes, maximumBytes: maximumBytes)
            try check()
            return bytes
        }

        func finishSending() async throws {
            try check()
            try await stream.finishSending()
        }

        func forward(_ socket: DaemonClusterServiceSocket) async throws {
            try await socket.forward(stream: stream, revalidate: check)
        }

        func cancel() {
            monitor.cancel()
            stream.cancel()
        }

        private func check() throws {
            do { try requireCurrent() }
            catch {
                cancel()
                throw error
            }
        }
    }

    let store: SQLiteStateStore
    let links: DaemonClusterControlLinks
    private let auditRecorder: (any ControlSecurityAuditRecording)?

    init(store: SQLiteStateStore, links: DaemonClusterControlLinks, auditRecorder: (any ControlSecurityAuditRecording)? = nil) {
        self.store = store
        self.links = links
        self.auditRecorder = auditRecorder
    }

    func open(
        _ request: ClusterWorkerServiceStreamRequest, timeout: Duration,
        relayedFrom source: DaemonClusterControlLinks.Link? = nil,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> Connection {
        try authorize()
        let scope = request.target
        let project = scope.binding.projectUUID
        let node = scope.targetNodeUUID
        let membership = ClusterWorkerRemovalRepository(store: store)
        let dispatch = DaemonClusterWorkerLifecycleDispatch(repository: membership, links: links)
        let journal = ClusterInitialUpJournal(store: store)
        guard scope.targets.count == 1, let target = scope.targets.first,
              let authority = try membership.controlAuthority(),
              request.sourceNodeUUID == (source?.target.nodeUUID ?? authority.controlNodeUUID),
              source.map({ $0.authority == authority }) ?? true,
              let status = try journal.projectStatus(project: project, authority: authority), status.operationKind == "up",
              let assignment = status.nodes[node], assignment.outcome == .executed,
              assignment.binding == scope.binding, assignment.operation == scope.operationUUID else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let placement = try ClusterSupersededStopPlan.placementMap(status.inputs, project: project)
        guard placement.replicas.contains(where: {
            $0.nodeUUID == node && $0.epoch == target.placementEpoch && $0.serviceName == request.serviceName
                && $0.placementID(projectUUID: project) == target.placementID.uuidString.lowercased()
        }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }

        let link = try dispatch.currentLink(node: node, authority: authority)
        let requireCurrent: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try authorize()
            guard try dispatch.currentLink(node: node, authority: authority).id == link.id,
                  try journal.projectStatus(project: project, authority: authority) == status else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            if let source, try dispatch.currentLink(node: source.target.nodeUUID, authority: authority).id != source.id {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try link.session.requireUnfenced()
        }
        let stream = try await link.session.openServiceStream(request, timeout: timeout, recorder: auditRecorder, authorize: requireCurrent)
        return Connection(stream: stream, requireCurrent: requireCurrent)
    }
}
