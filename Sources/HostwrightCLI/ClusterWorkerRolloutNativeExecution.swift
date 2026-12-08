import Foundation
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightRuntime
import HostwrightState

package struct ClusterWorkerRolloutNativeExecution: Sendable {
    package enum Result: Equatable, Sendable {
        case stopped
        case held
        case expiredUnopened
    }

    private let store: SQLiteStateStore
    private let environment: CLIEnvironment

    package init(store: SQLiteStateStore, environment: CLIEnvironment) {
        self.store = store
        self.environment = environment
    }

    package func stop(
        _ authorization: ClusterWorkerRolloutPreparation.Authorization, authority: ClusterWorkerAssignmentAuthority,
        requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> Result {
        let dispatch = authorization.dispatch
        let permit = dispatch.permit
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let preparations = ClusterWorkerRolloutPreparationRepository(store: store)
        let validate = Self.liveValidator(requireLiveSession)
        return try await journal.withCurrent(permit.assignment, operationUUID: permit.operationUUID, authority: authority) { assignment in
            try validate()
            guard let prepared = try preparations.load(authorization, assignment: assignment, authority: authority, requireSession: validate),
                  let runtime = try environment.runtimeAdapterForProvider(.appleContainerization) as? AppleContainerizationRuntimeAdapter else {
                throw ClusterAssignmentStateError.invalidAuthority
            }
            let effect = try ExactStop(prepared, assignment: assignment)
            let inventory = try await runtime.passiveInventory(expectedCapabilitySHA256: effect.context.capabilitySHA256)
            try validate()
            if effect.isRunning(inventory), effect.isBeforeExpiry {
                let evidence = try await runtime.localImageEvidence(for: effect.imageLock.resolvedReference)
                try effect.imageLock.verify(evidence, providerID: effect.context.providerID,
                    capabilitySHA256: effect.context.capabilitySHA256, nodeUUID: assignment.nodeUUID)
                try validate()
            }
            let claim = try preparations.claim(authorization, assignment: assignment, authority: authority, inventory: inventory,
                now: Date(), requireSession: validate)
            if case .expiredUnopened = claim { return .expiredUnopened }
            if effect.isStopped(inventory) { return .stopped }
            guard effect.isRunning(inventory), effect.isBeforeExpiry else { return .held }
            let requireDispatch: @Sendable () throws -> Void = {
                try validate()
                guard effect.isBeforeExpiry,
                      try preparations.claim(authorization, assignment: assignment, authority: authority, inventory: nil,
                        now: Date(), requireSession: validate) == claim else { throw ClusterDisruptionPermitError.stalePermit }
            }
            do {
                try await RuntimeActivationAuthority.$validator.withValue(requireDispatch) {
                    try RuntimeActivationAuthority.validate()
                    _ = try await runtime.stopExactRunningInstance(effect.request, identity: effect.identity, confirmation: effect.confirmation)
                }
            } catch is RuntimeAdapterError {
                // The helper can complete the stop before the reply reaches this worker.
                try validate()
            }
            let observed = try await runtime.passiveInventory(expectedCapabilitySHA256: effect.context.capabilitySHA256)
            try validate()
            return effect.isStopped(observed) ? .stopped : .held
        }
    }

    package enum CandidateResult: Equatable, Sendable {
        case running(ClusterWorkerRolloutPreparationRepository.Candidate)
        case held
    }

    package func stopOnControl(
        wave: ClusterDisruptionPermitRepository.AuthorizedWave, dispatch: ClusterDisruptionDispatch,
        operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority,
        budget: [ClusterDisruptionObservation], authorize: @escaping @Sendable () throws -> Void
    ) async throws -> Result {
        let permits = ClusterDisruptionPermitRepository(store: store)
        let validate = Self.liveValidator(authorize)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
            try validate()
            let effect = try controlEffect(wave: wave, dispatch: dispatch, operation: operation, authority: authority, permits: permits)
            guard let runtime = try environment.runtimeAdapterForProvider(.appleContainerization) as? AppleContainerizationRuntimeAdapter else {
                throw ClusterAssignmentStateError.invalidAuthority
            }
            let inventory = try await runtime.passiveInventory(expectedCapabilitySHA256: effect.context.capabilitySHA256)
            try validate()
            let previous = try permits.claimControlStop(wave: wave, dispatch: dispatch, operation: operation, authority: authority, now: Date())
            if previous == .expiredUnopened { return .expiredUnopened }
            if previous == .opened { return effect.isStopped(inventory) ? .stopped : .held }
            guard effect.isRunning(inventory), effect.isBeforeExpiry else { return .held }
            let evidence = try await runtime.localImageEvidence(for: effect.imageLock.resolvedReference)
            try effect.imageLock.verify(evidence, providerID: effect.context.providerID,
                capabilitySHA256: effect.context.capabilitySHA256, nodeUUID: authority.controlNodeUUID)
            try validate()
            guard try permits.claimControlStop(wave: wave, dispatch: dispatch, operation: operation, authority: authority,
                now: Date(), observations: budget, open: true) == .newlyOpened else { return .held }
            do {
                try await RuntimeActivationAuthority.$validator.withValue({
                    try validate()
                    guard try permits.claimControlStop(wave: wave, dispatch: dispatch, operation: operation, authority: authority,
                        now: Date(), observations: budget) == .opened else { throw ClusterDisruptionPermitError.stalePermit }
                }) {
                    try RuntimeActivationAuthority.validate()
                    _ = try await runtime.stopExactRunningInstance(effect.request, identity: effect.identity, confirmation: effect.confirmation)
                }
            } catch is RuntimeAdapterError {
                try validate()
            }
            let observed = try await runtime.passiveInventory(expectedCapabilitySHA256: effect.context.capabilitySHA256)
            try validate()
            _ = try permits.controlStopContext(wave: wave, dispatch: dispatch, operation: operation, authority: authority, now: Date())
            return effect.isStopped(observed) ? .stopped : .held
        }
    }

    package func startCandidate(
        _ authorization: ClusterWorkerRolloutPreparation.Authorization, authority: ClusterWorkerAssignmentAuthority,
        requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> CandidateResult {
        let permit = authorization.dispatch.permit
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let preparations = ClusterWorkerRolloutPreparationRepository(store: store)
        let validate = Self.liveValidator(requireLiveSession)
        return try await journal.withCurrent(permit.assignment, operationUUID: permit.operationUUID, authority: authority) { assignment in
            try validate()
            guard let prepared = try preparations.load(authorization, assignment: assignment, authority: authority, requireSession: validate),
                  let runtime = try environment.runtimeAdapterForProvider(.appleContainerization) as? AppleContainerizationRuntimeAdapter else {
                throw ClusterAssignmentStateError.invalidAuthority
            }
            let effect = try ExactStop(prepared, assignment: assignment)
            guard case .opened = try preparations.claim(authorization, assignment: assignment, authority: authority, inventory: nil,
                                                         now: Date(), requireSession: validate) else { return .held }
            return try await Self.ensureCandidate(effect, runtime: runtime, validate: validate, load: {
                try preparations.loadCandidate(authorization, assignment: assignment, authority: authority, requireSession: validate)
            }, record: { witness in
                try preparations.recordCandidate(witness, authorization: authorization, assignment: assignment, authority: authority, requireSession: validate)
            })
        }
    }

    package func startCandidateOnControl(
        wave: ClusterDisruptionPermitRepository.AuthorizedWave, dispatch: ClusterDisruptionDispatch,
        operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> CandidateResult {
        let permits = ClusterDisruptionPermitRepository(store: store)
        let validate = Self.liveValidator {
            try authorize()
            guard try permits.claimControlStop(wave: wave, dispatch: dispatch, operation: operation,
                authority: authority, now: Date()) == .opened else { throw ClusterDisruptionPermitError.stalePermit }
        }
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
            try validate()
            let effect = try controlEffect(wave: wave, dispatch: dispatch, operation: operation, authority: authority, permits: permits)
            guard let runtime = try environment.runtimeAdapterForProvider(.appleContainerization) as? AppleContainerizationRuntimeAdapter else {
                throw ClusterAssignmentStateError.invalidAuthority
            }
            return try await Self.ensureCandidate(effect, runtime: runtime, validate: validate, load: {
                try permits.controlCandidate(wave: wave, dispatch: dispatch, operation: operation, authority: authority, now: Date())
            }, record: { witness in
                _ = try permits.controlCandidate(wave: wave, dispatch: dispatch, operation: operation, authority: authority,
                                                 now: Date(), recording: witness)
            })
        }
    }

    private static func ensureCandidate(
        _ effect: ExactStop, runtime: AppleContainerizationRuntimeAdapter, validate: @escaping @Sendable () throws -> Void,
        load: @escaping @Sendable () throws -> ClusterWorkerRolloutPreparationRepository.Candidate?,
        record: @Sendable (ClusterWorkerRolloutPreparationRepository.Candidate) throws -> Void
    ) async throws -> CandidateResult {
        let candidate = effect.candidate
        func inventory() async throws -> RuntimeInventory {
            try validate()
            let latest = try await runtime.passiveInventory(expectedCapabilitySHA256: effect.context.capabilitySHA256)
            try validate()
            return latest
        }
        var observed = try await inventory()
        guard effect.isStopped(observed) else { return .held }
        let saved = try load()
        if candidate.container(in: observed) == nil {
            guard saved == nil, !candidate.hasConflictingIdentity(in: observed), effect.isBeforeExpiry else { return .held }
            let image = try await runtime.localImageEvidence(for: candidate.service.image)
            try effect.imageLock.verify(image, providerID: effect.context.providerID,
                capabilitySHA256: effect.context.capabilitySHA256, nodeUUID: effect.context.clusterNodeUUID)
            do {
                try await RuntimeActivationAuthority.$validator.withValue({
                    try validate()
                    guard effect.isBeforeExpiry else { throw ClusterDisruptionPermitError.stalePermit }
                }) {
                    try RuntimeActivationAuthority.validate()
                    _ = try await runtime.execute(.init(kind: .create, identity: candidate.service.identity,
                        resourceIdentifier: candidate.identifier, isDestructive: false,
                        summary: "Create the approved rollout candidate.", desiredService: candidate.service),
                        confirmation: candidate.confirmation)
                }
            } catch is RuntimeAdapterError {
                try validate()
            }
            observed = try await inventory()
        }
        guard effect.isStopped(observed), let native = candidate.container(in: observed),
              let instance = UUID(uuidString: native.runtimeID), [.stopped, .running].contains(native.lifecycle) else { return .held }
        let witness = ClusterWorkerRolloutPreparationRepository.Candidate(instanceUUID: instance,
            resourceIdentifier: candidate.identifier, ownership: candidate.ownership)
        if let saved {
            guard saved == witness else { return .held }
        } else {
            guard native.lifecycle == .stopped else { return .held }
            try record(witness)
        }
        if native.lifecycle == .running { return .running(witness) }
        guard effect.isBeforeExpiry else { return .held }
        do {
            let request = ContainerizationHelperInstancePayload(resourceIdentifier: witness.resourceIdentifier,
                runtimeInstanceUUID: witness.instanceUUID, expectedOwnership: witness.ownership)
            try await RuntimeActivationAuthority.$validator.withValue({
                try validate()
                guard effect.isBeforeExpiry,
                      try load() == witness else {
                    throw ClusterDisruptionPermitError.stalePermit
                }
            }) {
                try RuntimeActivationAuthority.validate()
                _ = try await runtime.startExactFreshInstance(request, identity: candidate.service.identity, confirmation: candidate.confirmation)
            }
        } catch is RuntimeAdapterError {
            try validate()
        }
        observed = try await inventory()
        guard effect.isStopped(observed), let running = candidate.container(in: observed), running.lifecycle == .running,
              UUID(uuidString: running.runtimeID) == witness.instanceUUID else { return .held }
        return .running(witness)
    }

    package func retirePredecessor(
        _ authorization: ClusterWorkerRolloutPreparation.Authorization, authority: ClusterWorkerAssignmentAuthority,
        requireLiveSession: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRolloutPreparationRepository.Retirement? {
        let permit = authorization.dispatch.permit
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let preparations = ClusterWorkerRolloutPreparationRepository(store: store)
        let validate = Self.liveValidator(requireLiveSession)
        return try await journal.withCurrent(permit.assignment, operationUUID: permit.operationUUID, authority: authority) { assignment in
            try validate()
            guard let prepared = try preparations.load(authorization, assignment: assignment, authority: authority, requireSession: validate),
                  let witness = try preparations.loadCandidate(authorization, assignment: assignment, authority: authority, requireSession: validate),
                  let runtime = try environment.runtimeAdapterForProvider(.appleContainerization) as? AppleContainerizationRuntimeAdapter else {
                return nil
            }
            let effect = try ExactStop(prepared, assignment: assignment)
            let manifest = try ManifestValidator.validated(assignment.inputs.canonicalManifest)
            let definitions = manifest.services.filter { $0.name == effect.candidate.service.logicalServiceName }
            guard definitions.count == 1, let service = definitions.first, service.health == nil else { return nil }
            func inventory() async throws -> RuntimeInventory {
                try validate()
                let latest = try await runtime.passiveInventory(expectedCapabilitySHA256: effect.context.capabilitySHA256)
                try validate()
                return latest
            }
            var observed = try await inventory()
            guard effect.candidate.matchesRunning(witness, in: observed),
                  try await verifyCandidateProbes(witness, effect: effect, runtime: runtime, validate: validate) else { return nil }
            observed = try await inventory()
            try preparations.claimRetirement(witness, authorization: authorization, assignment: assignment, authority: authority,
                inventory: observed, observedAt: Date(), requireSession: validate)
            if effect.containsPredecessor(in: observed) {
                do {
                    try await RuntimeActivationAuthority.$validator.withValue({
                        try validate()
                        guard try preparations.loadCandidate(authorization, assignment: assignment, authority: authority, requireSession: validate) == witness else {
                            throw ClusterDisruptionPermitError.stalePermit
                        }
                    }) {
                        try RuntimeActivationAuthority.validate()
                        _ = try await runtime.deleteExactInactiveInstance(effect.request, identity: effect.identity, confirmation: effect.confirmation)
                    }
                } catch is RuntimeAdapterError {
                    try validate()
                }
                observed = try await inventory()
            }
            guard !effect.containsPredecessor(in: observed), effect.candidate.matchesRunning(witness, in: observed) else { return nil }
            let metadata = try lifecycleOwnershipMetadataJSON(identity: effect.candidate.service.identity, desiredService: effect.candidate.service,
                healthy: true, capabilitySHA256: effect.context.capabilitySHA256, planSHA256: authorization.planSHA256)
            return try preparations.completeRetirement(witness, authorization: authorization, assignment: assignment, authority: authority,
                inventory: observed, ownershipMetadataJSON: metadata, observedAt: Date(), requireSession: validate)
        }
    }

    package func retireOnControl(
        wave: ClusterDisruptionPermitRepository.AuthorizedWave, dispatch: ClusterDisruptionDispatch,
        operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority,
        authorize: @escaping @Sendable () throws -> Void
    ) async throws -> ClusterWorkerRolloutPreparationRepository.Candidate? {
        let permits = ClusterDisruptionPermitRepository(store: store)
        let validate = Self.liveValidator(authorize)
        return try await StateUpgradeService(store: store).withSerializedLifecycleMutation {
            try validate()
            guard try permits.authorizedWave(wave.approval.sha256(), operation: operation, authority: authority, now: Date()) == wave,
                  wave.dispatches.contains(dispatch) else { throw ClusterDisruptionPermitError.stalePermit }
            if let promoted = try permits.promotedControlCandidate(for: dispatch.permit.target,
                operation: operation.operationUUID, authority: authority, now: Date()) { return promoted }
            guard let candidate = try permits.controlCandidate(wave: wave, dispatch: dispatch, operation: operation, authority: authority, now: Date()),
                  let runtime = try environment.runtimeAdapterForProvider(.appleContainerization) as? AppleContainerizationRuntimeAdapter else { return nil }
            let effect = try controlEffect(wave: wave, dispatch: dispatch, operation: operation, authority: authority, permits: permits)
            let manifest = try ManifestValidator.validated(operation.inputs.canonicalManifest)
            guard let service = manifest.services.first(where: { $0.name == effect.candidate.service.logicalServiceName }),
                  service.health == nil else { return nil }
            func inventory() async throws -> RuntimeInventory {
                try validate()
                let observed = try await runtime.passiveInventory(expectedCapabilitySHA256: effect.context.capabilitySHA256)
                try validate()
                return observed
            }
            var observed = try await inventory()
            guard effect.candidate.matchesRunning(candidate, in: observed),
                  try await verifyCandidateProbes(candidate, effect: effect, runtime: runtime, validate: validate) else { return nil }
            observed = try await inventory()
            try permits.retireControlCandidate(candidate, wave: wave, dispatch: dispatch, operation: operation, authority: authority,
                                               inventory: observed, now: Date())
            if effect.containsPredecessor(in: observed) {
                guard effect.isStopped(observed) else { return nil }
                do {
                    try await RuntimeActivationAuthority.$validator.withValue({
                        try validate()
                        guard try permits.controlCandidate(wave: wave, dispatch: dispatch, operation: operation,
                            authority: authority, now: Date()) == candidate else { throw ClusterDisruptionPermitError.stalePermit }
                    }) {
                        try RuntimeActivationAuthority.validate()
                        _ = try await runtime.deleteExactInactiveInstance(effect.request, identity: effect.identity, confirmation: effect.confirmation)
                    }
                } catch is RuntimeAdapterError {
                    try validate()
                }
                observed = try await inventory()
            }
            guard !effect.containsPredecessor(in: observed), effect.candidate.matchesRunning(candidate, in: observed),
                  let planDigest = effect.confirmation.planHash else { return nil }
            let metadata = try lifecycleOwnershipMetadataJSON(identity: effect.candidate.service.identity, desiredService: effect.candidate.service,
                healthy: true, capabilitySHA256: effect.context.capabilitySHA256, planSHA256: planDigest)
            try permits.retireControlCandidate(candidate, wave: wave, dispatch: dispatch, operation: operation, authority: authority,
                                               inventory: observed, now: Date(), promotedMetadata: metadata)
            return candidate
        }
    }

    private func verifyCandidateProbes(
        _ candidate: ClusterWorkerRolloutPreparationRepository.Candidate, effect: ExactStop, runtime: AppleContainerizationRuntimeAdapter,
        validate: @Sendable () throws -> Void
    ) async throws -> Bool {
        let desired = effect.candidate.service
        let probes = desired.probes
        let kinds = RuntimeProbeKind.allCases.filter { probes[$0] != nil }
        if kinds.isEmpty { return true }
        let capability = try await runtime.capabilitySnapshot()
        guard capability.canonicalSHA256 == effect.context.capabilitySHA256,
              ContainerizationHelperExecProbeRequest.isSupported(by: capability) else { return false }
        let executor = ContainerizationLifecycleProbeExecutor(adapter: runtime, capability: capability,
            target: .init(resourceIdentifier: candidate.resourceIdentifier, runtimeInstanceUUID: candidate.instanceUUID,
                          expectedOwnership: candidate.ownership), desired: desired,
            nowMilliseconds: { Int64(Date().timeIntervalSince1970 * 1_000) })
        var snapshot = RuntimeProbeStateMachine.initialSnapshot(resourceIdentifier: candidate.resourceIdentifier, probes: probes,
            startedAtMilliseconds: executor.nowMilliseconds())
        for kind in kinds {
            while let state = snapshot.state(for: kind), state.phase != .succeeded {
                try validate()
                let now = executor.nowMilliseconds()
                guard state.phase != .failed, state.phase != .unavailable, now < effect.expiresAtMilliseconds else { return false }
                if state.nextAttemptAtMilliseconds > now {
                    try await Task.sleep(for: .milliseconds(min(250, state.nextAttemptAtMilliseconds - now)))
                    continue
                }
                guard let configured = probes[kind],
                      Int64(configured.timeoutSeconds) * 1_000 <= effect.expiresAtMilliseconds - now else { return false }
                let attempt = try RuntimeProbeStateMachine.markAttemptStarted(kind: kind, probes: probes, snapshot: snapshot, nowMilliseconds: now)
                let result = await executor.executeProbe(attempt.request)
                try validate()
                snapshot = try RuntimeProbeStateMachine.record(result, request: attempt.request, probes: probes, snapshot: attempt.snapshot)
            }
        }
        guard kinds.allSatisfy({ snapshot.state(for: $0)?.phase == .succeeded }) else { return false }
        try await executor.requireCurrent()
        return true
    }

    private func controlEffect(
        wave: ClusterDisruptionPermitRepository.AuthorizedWave, dispatch: ClusterDisruptionDispatch,
        operation: ClusterInitialUpJournal.Entry, authority: ClusterWorkerRemovalAuthority, permits: ClusterDisruptionPermitRepository
    ) throws -> ExactStop {
        let local = try permits.controlStopContext(wave: wave, dispatch: dispatch, operation: operation, authority: authority, now: Date())
        guard let project = local.owner.projectResourceUUID,
              let approved = wave.approval.targets.first(where: {
                  $0.placement.identifier(projectUUID: operation.projectUUID) == dispatch.permit.target.placementID.uuidString.lowercased()
              }) else { throw ClusterAssignmentStateError.invalidAuthority }
        let owner = local.owner
        let witness = RuntimeInventoryOwnershipEvidence(resourceUUID: owner.resourceUUID, projectUUID: project,
            resourceGeneration: owner.resourceGeneration, projectGeneration: owner.projectGeneration, providerID: .appleContainerization,
            providerGeneration: owner.providerGeneration, fencingToken: owner.fencingToken)
        return try ExactStop(canonicalPlan: local.preparation.canonicalPlan, instance: local.preparation.nativePredecessorUUID,
            identifier: owner.resourceIdentifier, owner: witness, dispatch: dispatch, planSHA256: approved.workerPlanSHA256,
            manifestSHA256: wave.approval.desiredManifestSHA256, expiresAt: wave.expiresAtMilliseconds, assignment: local.assignment)
    }

    private static func liveValidator(
        _ requireLiveSession: @escaping @Sendable () throws -> Void
    ) -> @Sendable () throws -> Void {
        let inherited = RuntimeActivationAuthority.validator
        return {
            try Task.checkCancellation()
            try inherited?()
            try requireLiveSession()
        }
    }

    private struct ExactStop: Sendable {
        let request: ContainerizationHelperInstancePayload
        let identity: RuntimeServiceIdentity
        let context: RuntimeMutationContext
        let imageLock: RuntimeImageDigestLock
        let candidate: CandidateEffect
        let confirmation: RuntimeMutationConfirmation
        let expiresAtMilliseconds: Int64

        init(_ prepared: ClusterWorkerRolloutPreparation, assignment: ClusterAcceptedAssignment) throws {
            let authorization = prepared.authorization
            try self.init(canonicalPlan: prepared.canonicalPlan, instance: prepared.nativePredecessorUUID,
                identifier: prepared.predecessorResourceIdentifier, owner: prepared.nativePredecessor, dispatch: authorization.dispatch,
                planSHA256: authorization.planSHA256, manifestSHA256: authorization.manifestSHA256,
                expiresAt: authorization.expiresAtMilliseconds, assignment: assignment)
        }

        init(
            canonicalPlan: String, instance: UUID, identifier: String, owner: RuntimeInventoryOwnershipEvidence,
            dispatch: ClusterDisruptionDispatch, planSHA256: String, manifestSHA256: String, expiresAt: Int64,
            assignment: ClusterAcceptedAssignment
        ) throws {
            let plan = try JSONDecoder().decode(LifecyclePlan.self, from: Data(canonicalPlan.utf8))
            let stop = plan.nodes.filter { $0.action == .stop }
            let candidate = plan.nodes.filter { $0.action == .create }
            guard try plan.canonicalJSON() == canonicalPlan, plan.command == .update, plan.providerID == .appleContainerization,
                  plan.planSHA256 == planSHA256, plan.manifestSHA256 == manifestSHA256,
                  plan.projectResourceUUID == assignment.binding.projectUUID.uuidString.lowercased(),
                  plan.clusterScope?.nodeUUID == assignment.nodeUUID, plan.clusterScope?.operationUUID == assignment.clusterOperationUUID,
                  plan.clusterScope?.fencingToken == assignment.binding.fencingToken,
                  plan.clusterScope?.assignmentGeneration == assignment.binding.generation,
                  plan.clusterScope?.placementMapSHA256 == assignment.binding.placementMapSHA256,
                  stop.count == 1, let stop = stop.first, stop.resourceIdentifier == identifier,
                  stop.resourceUUID == owner.resourceUUID, stop.resourceGeneration == owner.resourceGeneration, stop.fencingToken == owner.fencingToken,
                  stop.clusterPlacement?.placementID == dispatch.permit.target.placementID, stop.clusterPlacement?.nodeUUID == assignment.nodeUUID,
                  stop.clusterPlacement?.epoch == dispatch.permit.target.placementEpoch,
                  candidate.count == 1, let candidate = candidate.first, candidate.clusterPlacement == stop.clusterPlacement,
                  candidate.resourceUUID == dispatch.replacementResourceUUID.uuidString.lowercased(),
                  candidate.fencingToken == owner.fencingToken, candidate.resourceGeneration > owner.resourceGeneration else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let service = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(candidate.desiredSpecificationJSONRedacted)
            guard service.logicalServiceName == stop.serviceName,
                  RuntimeManagedResourceIdentity.isScopedCurrentIdentifier(identifier, for: service.identity),
                  let lock = service.imageLock, lock.nodeUUID == assignment.nodeUUID, lock.capabilitySHA256 == plan.capabilitySHA256 else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            identity = service.identity
            imageLock = lock
            self.candidate = try CandidateEffect(plan: plan, node: candidate, service: service, lock: lock, assignment: assignment, dispatch: dispatch)
            request = .init(resourceIdentifier: identifier, runtimeInstanceUUID: instance, expectedOwnership: owner)
            context = .init(providerID: owner.providerID, capabilitySHA256: plan.capabilitySHA256,
                operationID: HostwrightResourceUUID.legacy(kind: "cluster-rollout-predecessor-stop", identifier: dispatch.permit.id.uuidString.lowercased()),
                resourceUUID: owner.resourceUUID, resourceGeneration: owner.resourceGeneration, projectResourceUUID: owner.projectUUID,
                projectGeneration: owner.projectGeneration, providerGeneration: owner.providerGeneration, fencingToken: owner.fencingToken,
                clusterNodeUUID: assignment.nodeUUID)
            confirmation = .init(confirmed: true, reason: "Confirmed rollout predecessor stop", planHash: plan.planSHA256,
                manifestHash: plan.manifestSHA256, context: context)
            expiresAtMilliseconds = expiresAt
        }

        var isBeforeExpiry: Bool {
            Date().timeIntervalSince1970 * 1_000 < Double(expiresAtMilliseconds)
        }

        func isRunning(_ inventory: RuntimeInventory) -> Bool { exactContainer(inventory)?.lifecycle == .running }
        func isStopped(_ inventory: RuntimeInventory) -> Bool { exactContainer(inventory)?.lifecycle == .stopped }

        func containsPredecessor(in inventory: RuntimeInventory) -> Bool { !matchingContainers(inventory).isEmpty }

        private func matchingContainers(_ inventory: RuntimeInventory) -> [RuntimeInventoryContainer] {
            inventory.containers.filter {
                $0.name == request.resourceIdentifier || $0.ownership?.resourceUUID == request.expectedOwnership.resourceUUID ||
                    UUID(uuidString: $0.runtimeID) == request.runtimeInstanceUUID
            }
        }

        private func exactContainer(_ inventory: RuntimeInventory) -> RuntimeInventoryContainer? {
            guard inventory.authority == .appleContainerizationRuntimeList else { return nil }
            let matching = matchingContainers(inventory)
            guard matching.count == 1, let container = matching.first, container.name == request.resourceIdentifier,
                  container.ownership == request.expectedOwnership, UUID(uuidString: container.runtimeID) == request.runtimeInstanceUUID else {
                return nil
            }
            return container
        }
    }

    private struct CandidateEffect: Sendable {
        let service: DesiredRuntimeService
        let identifier: String
        let ownership: RuntimeInventoryOwnershipEvidence
        let confirmation: RuntimeMutationConfirmation
        let imageVariantDigest: String

        init(
            plan: LifecyclePlan, node: LifecyclePlanNode, service: DesiredRuntimeService, lock: RuntimeImageDigestLock,
            assignment: ClusterAcceptedAssignment, dispatch: ClusterDisruptionDispatch
        ) throws {
            guard let identifier = node.resourceIdentifier, service.image == lock.resolvedReference,
                  service.environment.allSatisfy({ !$0.isSensitive && $0.secretReference == nil }),
                  RuntimeManagedResourceIdentity.isScopedCurrentIdentifier(identifier, for: service.identity) else {
                throw ClusterAssignmentStateError.invalidBinding
            }
            let owner = RuntimeInventoryOwnershipEvidence(resourceUUID: node.resourceUUID, projectUUID: plan.projectResourceUUID,
                resourceGeneration: node.resourceGeneration, projectGeneration: plan.projectGeneration,
                providerID: plan.providerID, providerGeneration: plan.providerGeneration, fencingToken: node.fencingToken)
            let context = RuntimeMutationContext(providerID: plan.providerID, capabilitySHA256: plan.capabilitySHA256,
                operationID: HostwrightResourceUUID.legacy(kind: "cluster-rollout-candidate", identifier: dispatch.permit.id.uuidString.lowercased()),
                resourceUUID: owner.resourceUUID, resourceGeneration: owner.resourceGeneration, projectResourceUUID: owner.projectUUID,
                projectGeneration: owner.projectGeneration, providerGeneration: owner.providerGeneration, fencingToken: owner.fencingToken,
                clusterNodeUUID: assignment.nodeUUID)
            self.service = service
            self.identifier = identifier
            ownership = owner
            imageVariantDigest = lock.variantDigest
            confirmation = .init(confirmed: true, reason: "Confirmed rollout candidate", planHash: plan.planSHA256,
                manifestHash: plan.manifestSHA256, context: context)
        }

        func hasConflictingIdentity(in inventory: RuntimeInventory) -> Bool { !matches(inventory).isEmpty }

        func container(in inventory: RuntimeInventory) -> RuntimeInventoryContainer? {
            guard inventory.authority == .appleContainerizationRuntimeList else { return nil }
            let matches = matches(inventory)
            guard matches.count == 1, let native = matches.first, native.name == identifier, native.ownership == ownership,
                  native.imageID == imageVariantDigest else { return nil }
            let labels = Dictionary(native.labels.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
            guard labels.count == native.labels.count,
                  RuntimeManagedResourceIdentity.labelsMatch(labels, identity: service.identity, resourceIdentifier: identifier) else { return nil }
            return native
        }

        func matchesRunning(_ witness: ClusterWorkerRolloutPreparationRepository.Candidate, in inventory: RuntimeInventory) -> Bool {
            guard let native = container(in: inventory) else { return false }
            return native.lifecycle == .running && native.health.state != .unhealthy &&
                UUID(uuidString: native.runtimeID) == witness.instanceUUID && native.ownership == witness.ownership
        }

        private func matches(_ inventory: RuntimeInventory) -> [RuntimeInventoryContainer] {
            inventory.containers.filter { $0.name == identifier || $0.ownership?.resourceUUID == ownership.resourceUUID }
        }
    }
}
