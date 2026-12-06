import Foundation
import HostwrightRuntime

package struct ClusterReplicaObservation: Codable, Equatable, Sendable {
    package struct Native: Codable, Equatable, Sendable {
        package let lifecycle: RuntimeInventoryLifecycleState
        package let resourceUUID: UUID
        package let health: RuntimeInventoryHealth
        package let observedAtMilliseconds: Int64
        package let runtimeInstanceUUID: UUID?

        package init(
            lifecycle: RuntimeInventoryLifecycleState, resourceUUID: UUID, health: RuntimeInventoryHealth,
            observedAtMilliseconds: Int64, runtimeInstanceUUID: UUID?
        ) {
            self.lifecycle = lifecycle
            self.resourceUUID = resourceUUID
            self.health = health
            self.observedAtMilliseconds = observedAtMilliseconds
            self.runtimeInstanceUUID = runtimeInstanceUUID
        }
    }

    package let target: ClusterDependencyTarget
    package let observation: Native?

    package init(target: ClusterDependencyTarget, observation: Native?) {
        self.target = target
        self.observation = observation
    }
}
