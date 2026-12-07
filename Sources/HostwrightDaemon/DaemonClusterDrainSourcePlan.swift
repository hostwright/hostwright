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

    struct Prepared: Sendable {
        let plan: DaemonClusterDrainSourcePlan
        let binding: ClusterAssignmentBinding
        let inputs: ClusterAssignmentRecoveryInputs
        let placement: ClusterPlacementMap
    }

    static func preview(
        moves: [DaemonClusterDrainDestinationPlanner.Move], placement: ClusterPlacementMap,
        destinationMetadata: [ClusterPlacementMap.NodeMetadata], manifest: HostwrightManifest, entry: ClusterInitialUpJournal.Entry,
        source: DaemonClusterControlLinks.Link,
        planRemote: (ClusterWorkerPlanSliceRequest, DaemonClusterControlLinks.Link) async throws -> String
    ) async throws -> Prepared? {
        guard !moves.isEmpty else { return nil }
        let target = source.target.nodeUUID
        guard let predecessor = entry.assignments[target], predecessor.generation < Int64.max,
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
            replacedBy: map, manifest: manifest, source: target, control: source.authority.controlNodeUUID
        )
        guard Set(departures) == Set(replacements.keys) else { throw ClusterAssignmentStateError.invalidBinding }

        let inputs = try ClusterAssignmentRecoveryInputs(
            canonicalManifest: entry.inputs.canonicalManifest,
            canonicalPlacementMapJSON: String(decoding: try ControlPlaneCanonicalJSON.encode(map), as: UTF8.self)
        )
        let identity = try ControlPlaneCanonicalJSON.encode(Identity(
            clusterUUID: source.authority.clusterUUID, previousOperation: entry.operationUUID, sourceUUID: target,
            previousBinding: predecessor, replacementSHA256: inputs.placementMapSHA256, timeoutSeconds: entry.options.timeoutSeconds
        ))
        let fingerprint = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        func uuid(_ kind: String) throws -> UUID {
            guard let id = UUID(uuidString: HostwrightResourceUUID.legacy(kind: kind, identifier: fingerprint)) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            return id
        }
        let operation = try uuid("cluster-drain-stop-operation")
        let offer = try ClusterAssignmentOffer(
            assignmentUUID: uuid("cluster-drain-stop-assignment"), projectUUID: entry.projectUUID,
            generation: predecessor.generation + 1, fencingToken: uuid("cluster-drain-stop-fence"), inputs: inputs
        )
        let request = try ClusterWorkerPlanSliceRequest(
            targetNodeUUID: target, operationUUID: operation, offer: offer, command: .stop,
            timeoutSeconds: entry.options.timeoutSeconds, parallelism: 1, assignmentGenerations: [target: offer.generation],
            supersededStop: .init(predecessor: predecessor, previousOperationUUID: entry.operationUUID)
        )
        let digest = try await planRemote(request, source)
        let plan = Self(operationUUID: operation, assignmentGeneration: offer.generation, nodePlanSHA256: digest)
        return Prepared(plan: plan, binding: try offer.confirmed(nodePlanSHA256: digest), inputs: inputs, placement: map)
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
