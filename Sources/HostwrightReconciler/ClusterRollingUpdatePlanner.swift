import Foundation
import HostwrightManifest

package struct ClusterRollingUpdatePlanner: Sendable {
    package struct Observation: Equatable, Sendable {
        package let resourceUUID: UUID
        package let available: Bool

        package init(resourceUUID: UUID, available: Bool) {
            self.resourceUUID = resourceUUID
            self.available = available
        }
    }

    package struct Wave: Encodable, Equatable, Sendable {
        package struct Step: Encodable, Equatable, Sendable {
            package let id: String
            package let action: LifecyclePlanAction
            package let dependsOn: [String]
            package let requiredCondition: String?
            package let stableObservationSeconds: Int?
            package let requiredServices: [String: String]?

            init(
                id: String, action: LifecyclePlanAction, dependsOn: [String], requiredCondition: String? = nil,
                stableObservationSeconds: Int? = nil, requiredServices: [String: String]? = nil
            ) {
                self.id = id
                self.action = action
                self.dependsOn = dependsOn
                self.requiredCondition = requiredCondition
                self.stableObservationSeconds = stableObservationSeconds
                self.requiredServices = requiredServices
            }
        }

        package struct Replica: Encodable, Equatable, Sendable {
            package let placement: ClusterReplicaPlacement
            package let observedResourceUUID: UUID
            package let minimumAvailable: Int
            package let progressDeadlineSeconds: Int
            package let steps: [Step]
            package let workerPlanSHA256: String?
            package let replacementResourceUUID: UUID?

            init(
                placement: ClusterReplicaPlacement, observedResourceUUID: UUID, minimumAvailable: Int, progressDeadlineSeconds: Int,
                steps: [Step], workerPlanSHA256: String? = nil, replacementResourceUUID: UUID? = nil
            ) {
                self.placement = placement
                self.observedResourceUUID = observedResourceUUID
                self.minimumAvailable = minimumAvailable
                self.progressDeadlineSeconds = progressDeadlineSeconds
                self.steps = steps
                self.workerPlanSHA256 = workerPlanSHA256
                self.replacementResourceUUID = replacementResourceUUID
            }
        }

        package struct Worker: Encodable, Equatable, Sendable {
            package let nodeUUID: UUID
            package let replicas: [Replica]
        }

        package struct Hold: Encodable, Equatable, Sendable {
            package enum Reason: String, Encodable, Sendable {
                case unsupportedUpdateStrategy
                case surgeReservationRequired
                case dependencyPromotionRequired
                case dependencyObservationUnavailable
                case workerObservationUnavailable
                case workerPlanUnavailable
                case disruptionInFlight
                case disruptionBudget
                case waveParallelism
            }

            package let placement: ClusterReplicaPlacement
            package let reason: Reason
            package let requiredServices: [String]?
            package let availableAfterDisruption: Int?
            package let minimumAvailable: Int?

            init(
                _ placement: ClusterReplicaPlacement, reason: Reason, requiredServices: [String]? = nil,
                availableAfterDisruption: Int? = nil, minimumAvailable: Int? = nil
            ) {
                self.placement = placement
                self.reason = reason
                self.requiredServices = requiredServices
                self.availableAfterDisruption = availableAfterDisruption
                self.minimumAvailable = minimumAvailable
            }
        }

        package enum Status: String, Encodable, Sendable { case planned, blocked, unchanged }

        package let status: Status
        package let workers: [Worker]
        package let held: [Hold]

        init(workers: [Worker], held: [Hold]) {
            status = workers.isEmpty ? (held.isEmpty ? .unchanged : .blocked) : .planned
            self.workers = workers
            self.held = held
        }

        package func requiringWorkerPlans(_ plans: [ClusterReplicaPlacement: (sha256: String, replacement: UUID)]) -> Self {
            var unresolved = held
            let verified = workers.compactMap { worker -> Worker? in
                let admitted = worker.replicas.compactMap { replica -> Replica? in
                    guard let plan = plans[replica.placement] else {
                        unresolved.append(.init(replica.placement, reason: .workerPlanUnavailable))
                        return nil
                    }
                    return .init(placement: replica.placement, observedResourceUUID: replica.observedResourceUUID,
                                 minimumAvailable: replica.minimumAvailable, progressDeadlineSeconds: replica.progressDeadlineSeconds,
                                 steps: replica.steps, workerPlanSHA256: plan.sha256, replacementResourceUUID: plan.replacement)
                }
                return admitted.isEmpty ? nil : Worker(nodeUUID: worker.nodeUUID, replicas: admitted)
            }
            return .init(workers: verified, held: unresolved)
        }
    }

    package enum Failure: Error, Equatable {
        case placementRequirementsChanged
        case invalidObservations
    }

    private let previous: [String: HostwrightService]
    private let desired: [String: HostwrightService]
    private let changed: Set<String>
    private let disruption: ClusterDisruptionPlanner
    private let replicas: [ClusterReplicaPlacement]
    package let observationReplicas: [ClusterReplicaPlacement]

    package init(
        current: HostwrightManifest, desired: HostwrightManifest, placements: ClusterPlacementMap, controlNodeUUID: UUID
    ) throws {
        var originalSettings = current
        var desiredSettings = desired
        originalSettings.services = []
        desiredSettings.services = []
        guard originalSettings == desiredSettings else { throw Failure.placementRequirementsChanged }
        try placements.validate(manifest: current, nodeUUID: controlNodeUUID, controlNodeUUID: controlNodeUUID)
        let previous = Dictionary(uniqueKeysWithValues: current.services.map { ($0.name, $0) })
        let committedLimits = previous.compactMapValues { service in
            service.update.strategy == .rolling && service.update.maxSurge == 0 && service.update.maxUnavailable > 0
                ? service.update.maxUnavailable : nil
        }
        disruption = try ClusterDisruptionPlanner(
            manifest: desired, placements: placements, controlNodeUUID: controlNodeUUID, mode: .rollout,
            committedMaximumUnavailable: committedLimits
        )
        let replacements = Dictionary(uniqueKeysWithValues: desired.services.map { ($0.name, $0) })
        guard Set(previous.keys) == Set(replacements.keys) else { throw Failure.placementRequirementsChanged }
        for (name, service) in replacements {
            guard let prior = previous[name], service.platform == prior.platform, service.resources == prior.resources,
                  service.scheduling == prior.scheduling, service.dependsOn == prior.dependsOn,
                  service.mounts == prior.mounts, service.volumes == prior.volumes, service.hostAccess == prior.hostAccess,
                  service.rosetta == prior.rosetta, service.virtualization == prior.virtualization,
                  service.publishedPorts == prior.publishedPorts, service.publishedSockets == prior.publishedSockets,
                  service.networks == prior.networks, service.networkPolicy == prior.networkPolicy, service.secretEnv == prior.secretEnv else {
                throw Failure.placementRequirementsChanged
            }
        }
        self.previous = previous
        self.desired = replacements
        let changed = Set(replacements.keys.filter { previous[$0] != replacements[$0] })
        self.changed = changed
        replicas = placements.replicas.filter { changed.contains($0.serviceName) }
        let dependencies = replacements.values.filter { changed.contains($0.name) }.flatMap { $0.dependsOn.keys }
        let relevant = changed.union(dependencies)
        observationReplicas = placements.replicas.filter { relevant.contains($0.serviceName) }
    }

    package func nextWave(
        observations: [ClusterReplicaPlacement: Observation], eligibleNodes: Set<UUID>, parallelism: Int,
        disruptionsInFlight: Set<ClusterReplicaPlacement> = [],
        completedReplacements: [ClusterReplicaPlacement: UUID] = [:]
    ) throws -> Wave {
        let observedPlacements = Set(observationReplicas)
        let completed = Set(completedReplacements.keys)
        guard parallelism > 0, Set(observations.keys).isSubset(of: observedPlacements), disruptionsInFlight.isSubset(of: observedPlacements),
              completed.isSubset(of: Set(replicas)), completed.isDisjoint(with: disruptionsInFlight),
              Set(completedReplacements.values).count == completed.count,
              Set(observations.values.map(\.resourceUUID)).count == observations.count else { throw Failure.invalidObservations }
        let currentObservations = observations.filter { replica, observation in
            guard !disruptionsInFlight.contains(replica) else { return false }
            return completedReplacements[replica].map { $0 == observation.resourceUUID } ?? true
        }
        let replicasByService = Dictionary(grouping: observationReplicas, by: \.serviceName)
        var held: [Wave.Hold] = []
        var candidates: [ClusterReplicaPlacement] = []
        for replica in replicas {
            if completed.contains(replica) {
                if currentObservations[replica]?.available != true {
                    held.append(.init(replica, reason: .workerObservationUnavailable))
                }
                continue
            }
            guard !disruptionsInFlight.contains(replica) else {
                held.append(.init(replica, reason: .disruptionInFlight))
                continue
            }
            guard let service = desired[replica.serviceName], let prior = previous[replica.serviceName] else {
                throw Failure.placementRequirementsChanged
            }
            guard service.update.strategy == .rolling, prior.update.strategy == .rolling else {
                held.append(.init(replica, reason: .unsupportedUpdateStrategy))
                continue
            }
            guard service.update.maxSurge == 0, prior.update.maxSurge == 0 else {
                held.append(.init(replica, reason: .surgeReservationRequired))
                continue
            }
            let prerequisites = changed.intersection(service.dependsOn.keys).sorted()
            guard prerequisites.isEmpty else {
                held.append(.init(replica, reason: .dependencyPromotionRequired, requiredServices: prerequisites))
                continue
            }
            let missing = service.dependsOn.filter { name, condition in
                let required = replicasByService[name, default: []]
                guard !required.isEmpty else { return true }
                switch condition {
                case .started: return required.contains { currentObservations[$0] == nil }
                case .ready: return required.contains { currentObservations[$0]?.available != true }
                case .completed: return true
                }
            }.keys.sorted()
            guard missing.isEmpty else {
                held.append(.init(replica, reason: .dependencyObservationUnavailable, requiredServices: missing))
                continue
            }
            guard eligibleNodes.contains(replica.nodeUUID), currentObservations[replica] != nil else {
                held.append(.init(replica, reason: .workerObservationUnavailable))
                continue
            }
            candidates.append(replica)
        }
        let available = Set(currentObservations.filter { $0.value.available }.keys)
        let decision = try disruption.nextWave(
            orderedCandidates: candidates, freshAvailable: available, disruptionsInFlight: disruptionsInFlight, promotedReplacements: []
        )
        held += decision.held.map {
            .init($0.replica, reason: .disruptionBudget, availableAfterDisruption: $0.availableAfterDisruption,
                  minimumAvailable: $0.minimumAvailable)
        }
        held += decision.admitted.dropFirst(parallelism).map { .init($0, reason: .waveParallelism) }
        let admitted = try decision.admitted.prefix(parallelism).map { replica in
            guard let prior = previous[replica.serviceName], let replacement = desired[replica.serviceName],
                  let observation = currentObservations[replica] else {
                throw Failure.invalidObservations
            }
            return Self.plan(
                replica, resource: observation.resourceUUID, minimumAvailable: try disruption.minimumAvailable(for: replica.serviceName),
                previous: prior, desired: replacement
            )
        }
        let grouped = Dictionary(grouping: admitted, by: { $0.placement.nodeUUID })
        let workers = grouped.keys.sorted { $0.uuidString < $1.uuidString }.map {
            Wave.Worker(nodeUUID: $0, replicas: grouped[$0, default: []])
        }
        return Wave(workers: workers, held: held)
    }

    private static func plan(
        _ replica: ClusterReplicaPlacement, resource: UUID, minimumAvailable: Int,
        previous: HostwrightService, desired: HostwrightService
    ) -> Wave.Replica {
        var steps: [Wave.Step] = []
        let prefix = "\(replica.serviceName)[\(replica.replicaIndex)]"
        let dependencies = desired.dependsOn.mapValues(\.rawValue)
        func append(
            _ name: String, _ action: LifecyclePlanAction, requires condition: String? = nil, stable: Int? = nil, checkDependencies: Bool = false
        ) {
            steps.append(.init(id: "\(prefix).\(name)", action: action, dependsOn: steps.last.map { [$0.id] } ?? [],
                               requiredCondition: condition, stableObservationSeconds: stable,
                               requiredServices: checkDependencies && !dependencies.isEmpty ? dependencies : nil))
        }
        append("prepare", .validate, requires: "revision-current", checkDependencies: true)
        if previous.hooks.preStop != nil { append("pre-stop-hook", .runHook) }
        append("quiesce", .stop)
        append("create", .create)
        append("start", .start)
        if desired.hooks.postStart != nil { append("post-start-hook", .runHook) }
        append("startup", .verify, requires: "probe-startup")
        append("readiness", .verify, requires: "probe-readiness")
        if desired.probes.liveness != nil { append("liveness", .verify, requires: "probe-liveness") }
        if desired.update.stableObservation > 0 {
            let probe = desired.probes.liveness == nil ? "probe-readiness" : "probe-liveness"
            append("stability", .verify, requires: probe, stable: desired.update.stableObservation)
        }
        append("promote", .promote, requires: "revision-healthy", checkDependencies: true)
        append("retire", .retire, requires: "candidate-promoted")
        return .init(placement: replica, observedResourceUUID: resource, minimumAvailable: minimumAvailable,
                     progressDeadlineSeconds: desired.update.progressDeadline, steps: steps)
    }
}
