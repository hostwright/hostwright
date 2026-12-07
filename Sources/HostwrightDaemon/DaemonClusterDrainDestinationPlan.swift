import Foundation
import HostwrightCLI
import HostwrightCluster
import HostwrightCore
import HostwrightManifest
import HostwrightState

struct DaemonClusterDrainDestinationPlan: Encodable, Equatable, Sendable {
    let nodeUUID: UUID
    let operationUUID: UUID
    let assignmentGeneration: Int64
    let nodePlanSHA256: String

    struct Prepared: Sendable {
        let plan: DaemonClusterDrainDestinationPlan
        let binding: ClusterAssignmentBinding
        let serverSHA256: String
        let imageTrust: ClusterDelegatedImageTrustBundle?
    }

    static func preview(
        moves: [DaemonClusterDrainDestinationPlanner.Move], source: DaemonClusterDrainSourcePlan.Prepared,
        entry: ClusterInitialUpJournal.Entry, manifest: HostwrightManifest, authority: ClusterWorkerRemovalAuthority,
        store: SQLiteStateStore, link: (UUID) throws -> DaemonClusterControlLinks.Link,
        planRemote: (ClusterWorkerPlanSliceRequest, DaemonClusterControlLinks.Link) async throws -> String
    ) async throws -> [Prepared] {
        let destinations = Set(moves.map(\.destination.nodeUUID))
        let sourceNode = moves.first?.source.nodeUUID
        let retainsSource = source.placement.replicas.contains { $0.nodeUUID == sourceNode }
        let operation = try retainsSource ? source.plan.operationUUID :
            deriveUUID("cluster-drain-destination-operation", source.plan.operationUUID.uuidString.lowercased())
        let offers = try Dictionary(uniqueKeysWithValues: destinations.map { node in
            let prior = entry.assignments[node]?.generation ?? 0
            guard prior < Int64.max else { throw ClusterAssignmentStateError.invalidBinding }
            let identity = "\(operation.uuidString.lowercased()):\(node.uuidString.lowercased())"
            let offer = try ClusterAssignmentOffer(
                assignmentUUID: deriveUUID("cluster-drain-destination-assignment", identity), projectUUID: entry.projectUUID,
                generation: prior + 1, fencingToken: deriveUUID("cluster-drain-destination-fence", identity), inputs: source.inputs
            )
            return (node, offer)
        })
        let replicas = Dictionary(grouping: source.placement.replicas, by: \.nodeUUID)
        let generations = try Dictionary(uniqueKeysWithValues: replicas.keys.map { node in
            if let offer = offers[node] { return (node, offer.generation) }
            if node == sourceNode { return (node, source.plan.assignmentGeneration) }
            guard let prior = entry.assignments[node], prior.generation < Int64.max else { throw ClusterAssignmentStateError.invalidBinding }
            return (node, prior.generation + 1)
        })
        let imageTrust = if manifest.imageTrust != nil {
            try ClusterWorkerImageTrust.delegate(
                manifest: manifest, servicesByNode: replicas.filter { destinations.contains($0.key) }.mapValues { Set($0.map(\.serviceName)) },
                offers: offers, control: authority.controlNodeUUID, operation: operation, store: store
            )
        } else {
            [UUID: ClusterDelegatedImageTrustBundle]()
        }

        var observed: [UUID: UUID] = [:]
        var plans: [Prepared] = []
        for (node, offer) in offers.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            let candidate = try link(node)
            let request = try ClusterWorkerPlanSliceRequest(
                targetNodeUUID: node, operationUUID: operation, offer: offer, command: .up,
                timeoutSeconds: entry.options.timeoutSeconds, parallelism: entry.options.parallelism,
                assignmentGenerations: generations, imageTrust: imageTrust[node]
            )
            let digest = try await planRemote(request, candidate)
            observed[node] = candidate.id
            plans.append(Prepared(
                plan: .init(nodeUUID: node, operationUUID: operation, assignmentGeneration: offer.generation, nodePlanSHA256: digest),
                binding: try offer.confirmed(nodePlanSHA256: digest), serverSHA256: candidate.session.worker.certificateSHA256,
                imageTrust: imageTrust[node]
            ))
        }
        guard try observed.allSatisfy({ try link($0.key).id == $0.value }) else {
            throw ClusterAssignmentStateError.staleAssignment
        }
        return plans
    }

    static func previewRetainedPeers(
        _ nodes: Set<UUID>, operation: UUID, inputs: ClusterAssignmentRecoveryInputs, entry: ClusterInitialUpJournal.Entry,
        link: (UUID) throws -> DaemonClusterControlLinks.Link,
        planRemote: (ClusterWorkerPlanSliceRequest, DaemonClusterControlLinks.Link) async throws -> String
    ) async throws -> [ClusterInitialUpJournal.DrainReservation.RetainedPeer] {
        var peers: [ClusterInitialUpJournal.DrainReservation.RetainedPeer] = []
        for node in nodes.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let prior = entry.assignments[node], prior.generation < Int64.max else { throw ClusterAssignmentStateError.invalidBinding }
            let identity = "\(operation.uuidString.lowercased()):\(node.uuidString.lowercased())"
            let offer = try ClusterAssignmentOffer(
                assignmentUUID: deriveUUID("cluster-drain-peer-assignment", identity), projectUUID: entry.projectUUID,
                generation: prior.generation + 1, fencingToken: deriveUUID("cluster-drain-peer-fence", identity), inputs: inputs
            )
            let registered = try link(node)
            let request = try ClusterWorkerPlanSliceRequest(
                targetNodeUUID: node, operationUUID: operation, offer: offer, command: .stop,
                timeoutSeconds: entry.options.timeoutSeconds, parallelism: 1, assignmentGenerations: [node: offer.generation],
                supersededStop: .init(predecessor: prior, previousOperationUUID: entry.operationUUID, retainsLocalPlacements: true)
            )
            let digest = try await planRemote(request, registered)
            guard try link(node).id == registered.id else { throw ClusterAssignmentStateError.staleAssignment }
            peers.append(.init(node: node, binding: try offer.confirmed(nodePlanSHA256: digest), serverSHA256: registered.target.serverSHA256))
        }
        return peers
    }

    private static func deriveUUID(_ kind: String, _ identity: String) throws -> UUID {
        guard let id = UUID(uuidString: HostwrightResourceUUID.legacy(kind: kind, identifier: identity)) else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        return id
    }
}
