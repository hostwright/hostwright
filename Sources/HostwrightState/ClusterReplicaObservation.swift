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
    package let unavailableAtMilliseconds: Int64?

    package init(target: ClusterDependencyTarget, observation: Native?, unavailableAtMilliseconds: Int64? = nil) {
        self.target = target
        self.observation = observation
        self.unavailableAtMilliseconds = unavailableAtMilliseconds
    }

    package var isValid: Bool {
        if let unavailableAtMilliseconds { return observation == nil && unavailableAtMilliseconds > 0 }
        return observation.map { $0.observedAtMilliseconds > 0 } ?? true
    }
}
