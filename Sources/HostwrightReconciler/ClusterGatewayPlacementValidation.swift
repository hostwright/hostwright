import Foundation
import HostwrightManifest
import HostwrightNetworking
import HostwrightState

package enum ClusterGatewayPlacementValidation {
    package enum Refusal: Error, CustomStringConvertible {
        case crossNodeUDP(service: String)
        case conflictingPort(node: UUID, port: Int, first: String, second: String)

        package var description: String {
            switch self {
            case .crossNodeUDP(let service):
                "Service '\(service)' publishes UDP in a cross-node project."
            case .conflictingPort(let node, let port, let first, let second):
                "Gateway TCP port \(port) on node \(node.uuidString.lowercased()) is shared by '\(first)' and '\(second)'."
            }
        }
    }

    private struct Route {
        let ports: ClosedRange<Int>
        let target: String
    }

    package static func endpointServices(
        manifest: HostwrightManifest, graph: ClusterReplicaActionGraph
    ) -> [ClusterServiceEndpointSlice.Service] {
        guard Set(graph.replicas.map(\.nodeUUID)).count > 1 else { return [] }
        let routes = tcpTargetRanges(manifest)
        let services = Dictionary(grouping: graph.replicas, by: \.serviceName)
        return services.keys.sorted().compactMap { name in
            guard let ports = routes[name] else { return nil }
            let replicas = services[name, default: []].map {
                ClusterServiceEndpointSlice.Replica(
                    nodeUUID: $0.nodeUUID, placementID: $0.placementID(projectUUID: graph.projectUUID), epoch: $0.epoch
                )
            }
            return .init(name: name, ports: ports.map(ClusterServiceEndpointSlice.PortSpan.init), replicas: replicas)
        }
    }

    package static func requireUniquePorts(manifest: HostwrightManifest, graph: ClusterReplicaActionGraph) throws {
        let nodes = Set(graph.replicas.map(\.nodeUUID))
        guard nodes.count > 1 else { return }
        let placements = Dictionary(grouping: graph.replicas, by: \.serviceName).mapValues { Set($0.map(\.nodeUUID)) }
        let services = manifest.services.sorted { $0.name < $1.name }
        if let service = services.first(where: { $0.publishedPorts.contains { $0.protocolName == .udp } }) {
            throw Refusal.crossNodeUDP(service: service.name)
        }
        let routesByService = tcpTargetRanges(manifest)

        for node in nodes.sorted(by: { $0.uuidString < $1.uuidString }) {
            var routes: [Route] = []
            for service in services {
                let serviceNodes = placements[service.name, default: []]
                if serviceNodes.contains(where: { $0 != node }) {
                    routes.append(contentsOf: routesByService[service.name, default: []].map { Route(ports: $0, target: service.name) })
                }
                if serviceNodes.contains(node) {
                    for binding in service.hostAccess where binding.protocolName == .tcp {
                        routes.append(Route(ports: binding.port...binding.port,
                            target: "hostAccess \(HostwrightHostAccessPolicy.endpointIdentity(binding))"))
                    }
                }
            }
            var longest: Route?
            for route in routes.sorted(by: { ($0.ports.lowerBound, $0.target) < ($1.ports.lowerBound, $1.target) }) {
                if let prior = longest, prior.ports.contains(route.ports.lowerBound), prior.target != route.target {
                    throw Refusal.conflictingPort(node: node, port: route.ports.lowerBound, first: prior.target, second: route.target)
                }
                if longest.map({ $0.ports.upperBound < route.ports.upperBound }) ?? true { longest = route }
            }
        }
    }

    static func permitsServiceStream(
        service: HostwrightService, port: UInt16, manifest: HostwrightManifest, placement: ClusterPlacementMap, source: UUID, control: UUID
    ) -> Bool {
        // The authenticated controller verifies the relay and forwards the original worker's node UUID.
        let published = placement.replicas.contains { $0.nodeUUID == source } &&
            service.publishedPorts.contains { $0.protocolName == .tcp && $0.containerPortRange.contains(Int(port)) }
        let ingress = source == control && manifest.ingress.values.contains { ingress in
            ingress.routes.contains { $0.targetService == service.name && $0.targetPort == Int(port) }
        }
        return published || ingress
    }

    private static func tcpTargetRanges(_ manifest: HostwrightManifest) -> [String: [ClosedRange<Int>]] {
        var ranges: [String: Set<ClosedRange<Int>>] = [:]
        for listener in manifest.ingress.values {
            for route in listener.routes {
                ranges[route.targetService, default: []].insert(route.targetPort...route.targetPort)
            }
        }
        for service in manifest.services {
            for mapping in service.publishedPorts where mapping.protocolName == .tcp {
                ranges[service.name, default: []].insert(mapping.containerPortRange)
            }
        }
        return ranges.mapValues { ports in
            ports.sorted { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }
        }
    }
}
