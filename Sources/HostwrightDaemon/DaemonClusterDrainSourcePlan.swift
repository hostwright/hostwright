import CryptoKit
import Foundation
import HostwrightCluster
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightState

struct DaemonClusterDrainSourcePlan: Encodable, Equatable, Sendable {
    let operationUUID: UUID
    let assignmentGeneration: Int64
    let nodePlanSHA256: String

    struct Proposal: Sendable {
        let source: UUID
        let operation: UUID
        let offer: ClusterAssignmentOffer
        let placement: ClusterPlacementMap
    }

    struct Prepared: Sendable {
        let plan: DaemonClusterDrainSourcePlan
        let binding: ClusterAssignmentBinding
        let proposal: Proposal

        var inputs: ClusterAssignmentRecoveryInputs { proposal.offer.inputs }
        var placement: ClusterPlacementMap { proposal.placement }
    }

    static func proposal(
        moves: [DaemonClusterDrainDestinationPlanner.Move], placement: ClusterPlacementMap,
        destinationMetadata: [ClusterPlacementMap.NodeMetadata], manifest: HostwrightManifest, entry: ClusterInitialUpJournal.Entry,
        source: UUID,
        authority: ClusterWorkerRemovalAuthority, operationKind: String
    ) throws -> Proposal {
        guard !moves.isEmpty, let predecessor = entry.assignments[source], predecessor.generation < Int64.max,
              Set(moves.map(\.source)).count == moves.count, placement.projectUUID == entry.projectUUID else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let replacements = Dictionary(uniqueKeysWithValues: moves.map { ($0.source, $0.destination) })
        let replicas = placement.replicas.map { replacements[$0] ?? $0 }
        let destinations = Set(moves.map(\.destination.nodeUUID))
        guard destinations == Set(destinationMetadata.map(\.nodeUUID)), destinations.count == destinationMetadata.count else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        var metadata = Dictionary(uniqueKeysWithValues: (placement.nodeMetadata ?? []).map { ($0.nodeUUID, $0) })
        for record in destinationMetadata {
            metadata[record.nodeUUID] = record
        }
        let assignedNodes = Set(replicas.map(\.nodeUUID))
        let current = assignedNodes.map { metadata[$0] ?? .init(nodeUUID: $0, labels: [:], taints: []) }
        let map = ClusterPlacementMap(projectUUID: entry.projectUUID, replicas: replicas, nodeMetadata: current)
        let departures = try placement.supersededLocalReplicas(
            replacedBy: map, manifest: manifest, source: source, control: authority.controlNodeUUID
        )
        guard Set(departures) == Set(replacements.keys) else { throw ClusterAssignmentStateError.invalidBinding }

        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: entry.inputs.canonicalManifest,
            canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(map), as: UTF8.self)
        )
        let identity = try ControlPlaneCanonicalJSON.encode(Identity(
            clusterUUID: authority.clusterUUID, previousOperation: entry.operationUUID, sourceUUID: source,
            previousBinding: predecessor, replacementSHA256: inputs.placementMapSHA256, timeoutSeconds: entry.options.timeoutSeconds
        ))
        let fingerprint = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        func uuid(_ kind: String) throws -> UUID {
            guard let id = UUID(uuidString: HostwrightResourceUUID.legacy(kind: kind, identifier: fingerprint)) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            return id
        }
        let operation = try uuid("\(operationKind)-operation")
        let offer = try ClusterAssignmentOffer(
            assignmentUUID: uuid("\(operationKind)-assignment"), projectUUID: entry.projectUUID,
            generation: predecessor.generation + 1, fencingToken: uuid("\(operationKind)-fence"), inputs: inputs
        )
        return Proposal(source: source, operation: operation, offer: offer, placement: map)
    }

    static func preview(
        moves: [DaemonClusterDrainDestinationPlanner.Move], placement: ClusterPlacementMap,
        destinationMetadata: [ClusterPlacementMap.NodeMetadata], manifest: HostwrightManifest, entry: ClusterInitialUpJournal.Entry,
        source: DaemonClusterControlLinks.Link,
        planRemote: (ClusterWorkerPlanSliceRequest, DaemonClusterControlLinks.Link) async throws -> String
    ) async throws -> Prepared? {
        guard !moves.isEmpty else { return nil }
        let proposed = try proposal(moves: moves, placement: placement, destinationMetadata: destinationMetadata, manifest: manifest, entry: entry,
                                    source: source.target.nodeUUID, authority: source.authority, operationKind: "cluster-drain-stop")
        guard let predecessor = entry.assignments[proposed.source] else { throw ClusterAssignmentStateError.invalidBinding }
        let request = try ClusterWorkerPlanSliceRequest(
            targetNodeUUID: proposed.source, operationUUID: proposed.operation, offer: proposed.offer, command: .stop,
            timeoutSeconds: entry.options.timeoutSeconds, parallelism: 1, assignmentGenerations: [proposed.source: proposed.offer.generation],
            supersededStop: .init(predecessor: predecessor, previousOperationUUID: entry.operationUUID)
        )
        let digest = try await planRemote(request, source)
        let plan = Self(operationUUID: proposed.operation, assignmentGeneration: proposed.offer.generation, nodePlanSHA256: digest)
        return Prepared(plan: plan, binding: try proposed.offer.confirmed(nodePlanSHA256: digest), proposal: proposed)
    }

    private struct Identity: Encodable {
        let clusterUUID: UUID
        let previousOperation: UUID
        let sourceUUID: UUID
        let previousBinding: ClusterAssignmentBinding
        let replacementSHA256: String
        let timeoutSeconds: Int
    }
}
