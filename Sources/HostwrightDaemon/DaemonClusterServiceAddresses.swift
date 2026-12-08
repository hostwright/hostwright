import Foundation
import HostwrightNetworking
import HostwrightRuntime
import HostwrightState

enum DaemonClusterServiceAddresses {
    struct Route: Sendable {
        let address: String
        let network: NetworkStateResourceRecord

        func matches(_ current: NetworkStateResourceRecord) -> Bool {
            current.id == network.id && current.projectUUID == network.projectUUID && current.runtimeName == network.runtimeName &&
                current.generation == network.generation && current.providerID == network.providerID &&
                current.providerGeneration == network.providerGeneration && current.fencingToken == network.fencingToken &&
                current.desiredSHA256 == network.desiredSHA256 && current.lifecycleState == .available && current.finalizerState == .active
        }

        func requireCurrent(in store: SQLiteStateStore) throws {
            guard let current = try store.networks.loadNetwork(id: network.id), matches(current) else {
                throw ClusterAssignmentStateError.staleAssignment
            }
        }
    }

    static func ownedRoutes(
        container: RuntimeInventoryContainer, owner: OwnershipRecord,
        networks: [NetworkStateResourceRecord], inventory: RuntimeInventory
    ) -> [Route] {
        guard let scope = container.ownership else { return [] }
        var routes: [String: [Route]] = [:]
        for attachment in container.networks {
            let records = networks.filter {
                $0.projectUUID == scope.projectUUID && $0.runtimeName == attachment.networkID
                    && $0.providerID == scope.providerID.rawValue && $0.providerGeneration == Int64(scope.providerGeneration)
                    && $0.lifecycleState == .available && $0.finalizerState == .active
            }
            let observations = inventory.networks.filter { $0.runtimeID == attachment.networkID }
            guard records.count == 1, let record = records.first, observations.count == 1, let network = observations.first,
                  let owned = network.ownership, owned.resourceUUID == record.id, owned.projectUUID == scope.projectUUID,
                  owned.projectGeneration == owner.projectGeneration, owned.providerID == scope.providerID,
                  owned.providerGeneration == scope.providerGeneration, Int64(owned.resourceGeneration) == record.generation,
                  owned.fencingToken == record.fencingToken else { continue }
            let subnets = network.addresses.filter {
                NetworkExposurePolicyValidation.canonicalCIDR($0) == $0 && !$0.hasSuffix("/0")
            }
            let infrastructure = Set(network.addresses.filter { !$0.contains("/") })
            for raw in attachment.addresses {
                guard let address = raw.split(separator: "/", maxSplits: 1).first.map(String.init),
                      address != attachment.gateway, address != "0.0.0.0", address != "::",
                      !infrastructure.contains(address), !NetworkBindAddressPolicy.isLocalhost(address),
                      subnets.contains(where: { NetworkExposurePolicyValidation.contains(address: address, in: $0) }) else { continue }
                if !routes[address, default: []].contains(where: { $0.network.id == record.id }) {
                    routes[address, default: []].append(Route(address: address, network: record))
                }
            }
        }
        return routes.keys.sorted().compactMap { address in
            guard let candidates = routes[address], candidates.count == 1 else { return nil }
            return candidates.first
        }
    }
}
