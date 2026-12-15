import Foundation
import HostwrightRuntime

package struct ClusterReplicaObservation: Codable, Equatable, Sendable {
    package struct Native: Codable, Equatable, Sendable {
        package enum Readiness: String, Codable, Sendable {
            case nativeHealth = "native-health"
            case runningWithoutHealthChecks = "running-without-health-checks"
            case configuredProbe = "configured-probe"
        }

        package struct AppleInstance: Codable, Equatable, Sendable {
            package let identifier: String
            package let timestamps: RuntimeContainerTimestamps

            package init?(container: RuntimeInventoryContainer, ownedIdentifier: String) {
                guard container.lifecycle == .running, container.runtimeID == ownedIdentifier,
                      container.name == ownedIdentifier, RuntimeManagedResourceIdentity.isCurrentIdentifier(ownedIdentifier),
                      let timestamps = container.timestamps, timestamps.startedAt != nil else { return nil }
                identifier = ownedIdentifier
                self.timestamps = timestamps
            }
        }

        package let appleInstance: AppleInstance?
        package let lifecycle: RuntimeInventoryLifecycleState
        package let resourceUUID: UUID
        package let health: RuntimeInventoryHealth
        package let observedAtMilliseconds: Int64
        package let runtimeInstanceUUID: UUID?
        package let readiness: Readiness?

        package init(
            lifecycle: RuntimeInventoryLifecycleState, resourceUUID: UUID, health: RuntimeInventoryHealth,
            observedAtMilliseconds: Int64, runtimeInstanceUUID: UUID?, readiness: Readiness? = nil,
            appleInstance: AppleInstance? = nil
        ) {
            self.appleInstance = appleInstance
            self.lifecycle = lifecycle
            self.resourceUUID = resourceUUID
            self.health = health
            self.observedAtMilliseconds = observedAtMilliseconds
            self.runtimeInstanceUUID = runtimeInstanceUUID
            self.readiness = readiness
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
        guard let observation else { return true }
        guard observation.observedAtMilliseconds > 0 else { return false }
        if let apple = observation.appleInstance {
            guard observation.lifecycle == .running, observation.runtimeInstanceUUID == nil,
                  apple.timestamps.startedAt != nil,
                  RuntimeManagedResourceIdentity.isCurrentIdentifier(apple.identifier) else { return false }
        }
        guard let readiness = observation.readiness else { return true }
        guard observation.lifecycle == .running else { return false }
        switch readiness {
        case .nativeHealth:
            return observation.health.availability == .available && observation.health.state == .healthy
        case .runningWithoutHealthChecks:
            return [.notConfigured, .unsupported].contains(observation.health.availability) && observation.health.state == nil
        case .configuredProbe:
            return observation.runtimeInstanceUUID != nil && observation.health.state != .unhealthy &&
                (observation.health.availability == .available && observation.health.state == .healthy ||
                    [.notConfigured, .unsupported].contains(observation.health.availability) && observation.health.state == nil)
        }
    }
}
