import CryptoKit
import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightObservability
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

struct DaemonClusterServiceRelay: Sendable {
    struct Opened {
        let stream: ClusterQUICStream
        let operationUUID: UUID
    }

    let store: SQLiteStateStore
    let links: DaemonClusterControlLinks
    let auditRecorder: (any ControlSecurityAuditRecording)?
    let controlRuntime: (@Sendable (RuntimeProviderID) throws -> any RuntimeAdapter)?

    init(
        store: SQLiteStateStore, links: DaemonClusterControlLinks, auditRecorder: (any ControlSecurityAuditRecording)? = nil,
        controlRuntime: (@Sendable (RuntimeProviderID) throws -> any RuntimeAdapter)? = nil
    ) {
        self.store = store
        self.links = links
        self.auditRecorder = auditRecorder
        self.controlRuntime = controlRuntime
    }

    static func open(
        _ request: ClusterServiceRelayWire.Request, on link: ClusterQUICLink,
        audit: ClusterExecutionWireAudit? = nil, timeout: Duration = .seconds(20),
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> Opened {
        try await withQUICTimeout(timeout) {
            try authorize()
            var stream: ClusterQUICStream?
            do {
                let bytes = try ControlPlaneCanonicalJSON.encode(request)
                let (receipt, opened) = try await ClusterExecutionWireAudit.run(audit, request: auditRequest(request, bytes),
                                                                                beginning: "issued") {
                    let opened = try await ClusterServiceRelayWire.open(request, on: link, authorize: authorize)
                    stream = opened.stream
                    try opened.authorize()
                    try await opened.stream.sendFrame(bytes, maximumPayloadBytes: ClusterServiceRelayWire.maximumOpenBytes)
                    guard let reply = try await opened.stream.receiveFrame(maximumPayloadBytes: ClusterServiceRelayWire.maximumReplyBytes) else {
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }
                    let receipt = try ClusterServiceRelayWire.Reply.decode(reply)
                    guard receipt.requestUUID == request.requestUUID, receipt.requestDigest == Data(SHA256.hash(data: bytes)) else {
                        throw ClusterEnrolledLinkError.unauthorizedPeer
                    }
                    try opened.authorize()
                    return (receipt, opened)
                } outcome: { _ in "opened" }
                try opened.authorize()
                if opened.traced {
                    try await opened.stream.traceServicePayload(operation: request.operationUUID)
                }
                try opened.authorize()
                return Opened(stream: opened.stream, operationUUID: receipt.operationUUID)
            } catch {
                stream?.cancel()
                throw error
            }
        }
    }

    private static func auditRequest(_ request: ClusterServiceRelayWire.Request, _ bytes: Data) -> ClusterExecutionWireAudit.Request {
        .init(scope: .relay, operation: request.operationUUID, request: request.requestUUID,
              worker: request.destinationNodeUUID, planSHA256: nil, command: "service-open", payload: bytes)
    }

    func serve(_ incoming: ClusterQUICStream, from source: DaemonClusterControlLinks.Link) async throws {
        let (request, bytes, traced) = try await withQUICTimeout(.seconds(5)) {
            let (request, bytes, traced) = try await ClusterServiceRelayWire.receiveRequest(
                on: incoming, requiresTrace: source.session.requiresTracedOperations
            ) {
                try source.session.requireUnfenced()
                guard links.areCurrent([source]) else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            }
            try ClusterNodeSessionMode(localRelease: HostwrightIdentity.version, peerRelease: request.release).require(.serviceStream)
            return (request, bytes, traced)
        }
        let node = source.target.nodeUUID
        let authority = source.authority
        let membership = ClusterWorkerRemovalRepository(store: store)
        let journal = ClusterInitialUpJournal(store: store)
        var verifiedOperation: UUID?
        var acknowledged = false
        defer {
            if !acknowledged, !Task.isCancelled {
                try? links.recordIfCurrent(source, requiring: [source]) {
                    try membership.requireActiveWorker(node, authority: authority, presentedLeaf: .server(source.session.worker.certificateSHA256))
                    let context = verifiedOperation.map { ClusterOperationContext(clusterOperationUUID: $0) } ?? .init()
                    try store.events.appendClusterEvent(.serviceStreamDenied, operation: context, nodeUUID: authority.controlNodeUUID,
                                                        severity: .warning)
                }
            }
        }
        guard node != request.destinationNodeUUID,
              let status = try journal.projectStatus(project: request.projectUUID, authority: authority),
              status.operationKind == "up",
              let sender = status.nodes[node], sender.outcome == .executed, sender.operation == request.operationUUID,
              sender.binding.assignmentUUID == request.sourceAssignmentUUID,
              let destination = status.nodes[request.destinationNodeUUID], destination.outcome == .executed else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        let map = try ClusterSupersededStopPlan.placementMap(status.inputs, project: request.projectUUID)
        let manifest = try ManifestValidator.validated(status.inputs.canonicalManifest)
        guard let replica = map.replicas.first(where: {
            $0.nodeUUID == request.destinationNodeUUID && $0.serviceName == request.service &&
                $0.placementID(projectUUID: request.projectUUID) == request.placementID.uuidString.lowercased()
        }), let service = manifest.services.first(where: { $0.name == request.service }) else {
            throw ClusterEnrolledLinkError.unauthorizedPeer
        }
        guard service.publishedPorts.contains(where: {
            $0.protocolName == .tcp && $0.containerPortRange.contains(Int(request.port))
        }) else { throw ClusterEnrolledLinkError.unauthorizedPeer }

        let requireCurrent: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            guard links.areCurrent([source]),
                  try journal.projectStatus(project: request.projectUUID, authority: authority) == status else {
                throw ClusterEnrolledLinkError.unauthorizedPeer
            }
            try membership.requireActiveWorker(node, authority: authority, presentedLeaf: .server(source.session.worker.certificateSHA256))
        }
        verifiedOperation = destination.operation
        let target = try ClusterDependencyTarget(projectUUID: request.projectUUID, nodeUUID: request.destinationNodeUUID,
            placementID: request.placementID, placementEpoch: replica.epoch, assignmentGeneration: destination.binding.generation)
        let open = try ClusterWorkerServiceStreamRequest(sourceNodeUUID: node, target: .init(targetNodeUUID: target.nodeUUID,
            operationUUID: destination.operation, binding: destination.binding, targets: [target], requestUUID: request.requestUUID),
            serviceName: request.service, port: request.port)
        let receipt = ClusterServiceRelayWire.Reply(requestUUID: request.requestUUID, requestDigest: Data(SHA256.hash(data: bytes)),
                            operationUUID: destination.operation)
        let audit = auditRecorder.map {
            ClusterExecutionWireAudit(recorder: $0, subject: node.uuidString.lowercased(), side: .control)
        }
        let attempt = Self.auditRequest(request, bytes)
        try requireCurrent()
        let acknowledge: @Sendable () async throws -> Void = {
            try await withQUICTimeout(.seconds(5)) {
                try requireCurrent()
                try await incoming.sendFrame(ControlPlaneCanonicalJSON.encode(receipt), maximumPayloadBytes: ClusterServiceRelayWire.maximumReplyBytes)
                if traced {
                    try await incoming.traceServicePayload(operation: request.operationUUID)
                }
            }
        }
        if target.nodeUUID == authority.controlNodeUUID {
            guard let controlRuntime else { throw ClusterEnrolledLinkError.unauthorizedPeer }
            let collector = ClusterAssignedReadinessCollection(store: store, runtime: controlRuntime)
            let serve = try await ClusterExecutionWireAudit.run(audit, request: attempt, beginning: "accepted") {
                try requireCurrent()
                return try await DaemonClusterWorkerService.openControl(open, store: store, status: status,
                    authority: authority, collector: collector, authorize: requireCurrent)
            } outcome: { _ in "opened" }
            try await acknowledge()
            acknowledged = true
            try await serve(incoming)
            return
        }
        let outgoing = try await ClusterExecutionWireAudit.run(audit, request: attempt, beginning: "accepted") {
            try await DaemonClusterServiceClient(store: store, links: links, auditRecorder: auditRecorder)
                .open(open, timeout: .seconds(10), relayedFrom: source, authorize: requireCurrent)
        } outcome: { _ in "opened" }
        defer { outgoing.cancel() }
        try await acknowledge()
        acknowledged = true

        try await store.events.withServiceTunnel(operationUUID: receipt.operationUUID, nodeUUID: target.nodeUUID) {
            try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Void.self) { tasks in
                    tasks.addTask {
                        while let bytes = try await incoming.receive() {
                            try await outgoing.send(bytes)
                        }
                        try await outgoing.finishSending()
                    }
                    tasks.addTask {
                        while let bytes = try await outgoing.receive() {
                            try requireCurrent()
                            try await incoming.send(bytes, priority: .bulk)
                        }
                        try requireCurrent()
                        try await incoming.finishSending()
                    }
                    tasks.addTask {
                        while true {
                            try await Task.sleep(for: .seconds(1))
                            try requireCurrent()
                        }
                    }
                    defer { tasks.cancelAll() }
                    do {
                        _ = try await tasks.next()
                        _ = try await tasks.next()
                    } catch {
                        incoming.cancel()
                        outgoing.cancel()
                        throw error
                    }
                }
            } onCancel: {
                incoming.cancel()
                outgoing.cancel()
            }
        }
    }
}
