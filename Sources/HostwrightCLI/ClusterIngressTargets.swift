import Foundation
import HostwrightManifest
import HostwrightNetworking
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

struct ClusterIngressTargets: Sendable {
    private struct Route: Hashable, Sendable {
        let service: String
        let port: Int
    }

    private let targets: [Route: ProjectClusterServiceTarget]

    // A remote-only route must remain resolvable with zero ready backends
    // while a lifecycle command starts or withdraws its assignment.
    static func holding(
        command: LifecycleCommand, assignment: ClusterAcceptedAssignment?
    ) throws -> Self? {
        guard let assignment else { return nil }
        switch command {
        case .up, .start, .stop, .down:
            return try Self(assignment: assignment, ready: [])
        default:
            return nil
        }
    }

    init(assignment: ClusterAcceptedAssignment, ready: Set<UUID>) throws {
        guard assignment.binding.manifestSHA256 == assignment.inputs.manifestSHA256,
              assignment.binding.placementMapSHA256 == assignment.inputs.placementMapSHA256 else {
            throw ClusterAssignmentStateError.invalidBinding
        }
        let project = assignment.binding.projectUUID
        let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
        let placement = try ClusterSupersededStopPlan.placementMap(assignment.inputs, project: project)
        let localServices = Set(placement.replicas.filter { $0.nodeUUID == assignment.nodeUUID }.map(\.serviceName))
        let remote = Dictionary(grouping: placement.replicas.filter { $0.nodeUUID != assignment.nodeUUID }, by: \.serviceName)
        let routes = Set(manifest.ingress.values.flatMap { listener in
            listener.routes.map { Route(service: $0.targetService, port: $0.targetPort) }
        })
        targets = Dictionary(uniqueKeysWithValues: routes.compactMap { route -> (Route, ProjectClusterServiceTarget)? in
            guard let candidates = remote[route.service] else { return nil }
            let nodes = Set(candidates.compactMap { replica -> UUID? in
                guard let id = UUID(uuidString: replica.placementID(projectUUID: project)), ready.contains(id) else { return nil }
                return replica.nodeUUID
            })
            guard !nodes.isEmpty || !localServices.contains(route.service) else { return nil }
            return (route, .init(projectUUID: project, assignmentUUID: assignment.binding.assignmentUUID,
                                 serviceName: route.service, nodeUUIDs: nodes))
        })
    }

    func target(service: String, port: Int) -> ProjectClusterServiceTarget? {
        targets[.init(service: service, port: port)]
    }
}

extension ProjectDNSLifecycleCoordinator {
    static func buildPlan(
        preparation: LifecycleCommandPreparation, observedState: ObservedRuntimeState, inventory: RuntimeInventory,
        gatewayBindings: [ProjectDNSHostAccessBinding] = [], ingressTargets: ClusterIngressTargets?
    ) throws -> ProjectDNSPlan {
        try ProjectDNSPlanBuilder.build(
            projectUUID: preparation.projectResourceUUID, desiredState: preparation.desiredState, observedState: observedState,
            runtimeInventory: inventory, certificates: preparation.certificates, ingress: preparation.ingress,
            projectID: preparation.projectID, resourceBindings: preparation.resourceBindings, gatewayBindings: gatewayBindings,
            clusterIngressTarget: ingressTargets.map { $0.target }
        )
    }
}
