import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightNetworking
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

enum ControlGatewayDNSBindings {
    static func currentGateway(
        preparation: LifecycleCommandPreparation, inventory: RuntimeInventory, store: SQLiteStateStore
    ) throws -> (address: String, subnet: String) {
        let provider = preparation.providerID
        guard (provider == .appleContainerCLI && inventory.authority == .appleContainerCLIRuntimeList)
                || (provider == .appleContainerization && inventory.authority == .appleContainerizationRuntimeList) else {
            throw ClusterAssignmentStateError.invalidAuthority
        }
        let desired = preparation.desiredState
        let shared = desired.networks.filter { network in
            network.ipv4.mode != .disabled && network.identity.projectUUID == preparation.projectResourceUUID
                && !desired.services.isEmpty && desired.services.allSatisfy { service in
                    service.networks.contains { $0.networkResourceUUID == network.identity.resourceUUID
                        && $0.networkRuntimeIdentifier == network.identity.runtimeIdentifier }
                }
        }
        guard shared.count == 1, let identity = shared.first?.identity,
              let record = try store.networks.loadNetwork(id: identity.resourceUUID),
              record.projectUUID == identity.projectUUID, record.runtimeName == identity.runtimeIdentifier,
              record.providerID == provider.rawValue, record.providerGeneration == Int64(preparation.providerGeneration),
              record.lifecycleState == .available, record.finalizerState == .active,
              let generation = Int(exactly: record.generation),
              let network = NetworkLifecycleCoordinator.exactNetwork(
                identity, in: inventory, providerID: provider, providerGeneration: preparation.providerGeneration,
                projectGeneration: preparation.projectGeneration, resourceGeneration: generation, fencingToken: record.fencingToken
              ),
              let live = ProjectDNSPlanBuilder.exactIPv4Gateway(network.addresses),
              let saved = ProjectDNSPlanBuilder.exactIPv4Gateway(record.observedIPv4), live == saved else {
            throw HostwrightDiagnostic(code: .daemonConflict, message: "Cluster DNS requires one current IPv4 project gateway.")
        }
        return live
    }

    static func make(
        manifest: HostwrightManifest, placement: ClusterPlacementMap, source: UUID, assignment: UUID,
        ready: Set<UUID>, address: String, subnet: String
    ) throws -> [ProjectDNSHostAccessBinding] {
        let project = placement.projectUUID
        let placements = Dictionary(grouping: placement.replicas.filter { replica in
            replica.nodeUUID != source && UUID(uuidString: replica.placementID(projectUUID: project)).map(ready.contains) == true
        }, by: \.serviceName)
        var bindings: [ProjectDNSHostAccessBinding] = []
        for service in manifest.services {
            let nodes = Set(placements[service.name, default: []].map(\.nodeUUID))
            guard !nodes.isEmpty else { continue }
            let target = ProjectClusterServiceTarget(
                projectUUID: project, assignmentUUID: assignment, serviceName: service.name, nodeUUIDs: nodes
            )
            var ports = Set<Int>()
            for mapping in service.publishedPorts where mapping.protocolName == .tcp {
                let range = mapping.containerPortRange
                let first = max(1_024, range.lowerBound)
                guard first <= range.upperBound else { continue }
                guard range.upperBound - first + 1 <= 4_096 else { throw portLimit() }
                ports.formUnion(first...range.upperBound)
                guard ports.count <= 4_096 - bindings.count else { throw portLimit() }
            }
            bindings.append(contentsOf: ports.sorted().map {
               ProjectDNSHostAccessBinding(clusterTarget: target, listenAddress: address, clientCIDR: subnet, port: $0)
            })
        }
        return bindings
    }

    private static func portLimit() -> HostwrightDiagnostic {
        HostwrightDiagnostic(code: .daemonConflict, message: "Cluster gateway ports exceed the durable listener reservation bounds.")
    }
}
