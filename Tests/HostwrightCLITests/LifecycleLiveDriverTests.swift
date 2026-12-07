import Foundation
import HostwrightCore
import HostwrightControlPlane
import HostwrightManifest
import HostwrightReconciler
@testable import HostwrightRuntime
import HostwrightSecrets
import HostwrightScheduler
@testable import HostwrightState
import XCTest
@testable import HostwrightCLI

final class LifecycleLiveDriverTests: XCTestCase {
    func testCompensatedCreateImmediatelyReleasesReservedPortAfterVerifiedAbsence() throws {
        try withFixture { fixture in
            fixture.manifestSource.replace(fixture.manifestSource.value + "    ports: [\"18180:8080\"]\n")
            try fixture.wait {
                await fixture.adapter.useAuthoritativeInventory()
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
                await fixture.adapter.setCreationFailure(true)
            }
            var environment = try fixture.localSchedulerEnvironment()
            func run(key: Int) throws -> CLIRunResult {
                environment.lifecycleOperationIdempotencyKeySHA256 = String(format: "%064x", key)
                let preview = fixture.options(command: .up, dryRun: true)
                let result = LifecycleCommandRunner(options: preview,
                    driver: LifecycleLiveDriver(environment: environment, options: preview)).run()
                XCTAssertEqual(result.exitCode, 0, result.standardError)
                let plan = try JSONDecoder().decode(LifecyclePlan.self, from: Data(result.standardOutput.utf8))
                let confirmed = fixture.options(command: .up, dryRun: false, confirmation: plan.planSHA256)
                return LifecycleCommandRunner(options: confirmed,
                    driver: LifecycleLiveDriver(environment: environment, options: confirmed)).run()
            }
            let failed = try run(key: 1)
            XCTAssertNotEqual(failed.exitCode, 0)
            XCTAssertTrue(failed.standardError.contains("compensated"), failed.standardError)
            let projectUUID = try fixture.store.desiredStates.loadProject(id: fixture.projectID).resourceUUID
            XCTAssertTrue(try fixture.store.networkPorts.loadProject(projectUUID: projectUUID).isEmpty)
            let prior = try XCTUnwrap(fixture.store.networkPorts.loadProject(
                projectUUID: projectUUID, includeReleased: true).first)
            XCTAssertEqual(prior.lifecycleState, .released)
            XCTAssertEqual(prior.finalizerState, .released)
            XCTAssertTrue(try fixture.wait { try await fixture.adapter.inventory() }.containers.isEmpty)
            XCTAssertTrue(try fixture.store.schedulerAdmissions.activeReservations().isEmpty)
            try fixture.wait { await fixture.adapter.setCreationFailure(false) }
            let retried = try run(key: 2)
            XCTAssertEqual(retried.exitCode, 0, retried.standardError)
            let renewed = try XCTUnwrap(fixture.store.networkPorts.loadProject(projectUUID: prior.projectUUID).first)
            XCTAssertEqual(renewed.hostPort, prior.hostPort)
            XCTAssertEqual(renewed.lifecycleState, .active)
            XCTAssertEqual(renewed.generation, 1)
            XCTAssertNotEqual(renewed.id, prior.id)
            XCTAssertNotEqual(renewed.operationGroupID, prior.operationGroupID)
        }
    }

    func testOwnedImageLeaseUsesItsOwnCapabilityContract() throws {
        try withFixture { fixture in
            try fixture.wait {
                await fixture.adapter.useAuthoritativeInventory()
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
            }
            let digest = "sha256:" + String(repeating: "a", count: 64)
            let reference = "registry.example/api@\(digest)"
            let timestamp = hostwrightTimestamp()
            let groupID = UUID().uuidString.lowercased()
            let group = OperationGroupRecord(
                id: groupID, operationID: groupID, groupKind: ImageOwnershipLedger.groupKind,
                projectID: nil, serviceName: nil, plannedActionType: "pull", status: .active,
                groupIdempotencyKey: groupID, planHash: String(repeating: "a", count: 64),
                checkpoint: "intent-persisted", lockOwner: "test", lockExpiresAt: nil,
                rollbackAvailable: true, manualRecoveryHintRedacted: "", createdAt: timestamp,
                updatedAt: timestamp, metadataJSONRedacted: "{}"
            )
            XCTAssertNotNil(try fixture.store.operationGroups.acquire(group).acquired)
            try fixture.store.operationGroups.finish(
                groupID: groupID, status: .succeeded, checkpoint: "verified",
                manualRecoveryHintRedacted: "", updatedAt: timestamp,
                metadataJSONRedacted: ImageOwnershipMetadataV1(changes: [
                    try ImageOwnershipChangeV1(action: .add, reference: reference,
                        digest: digest, providerID: RuntimeProviderID.appleContainerCLI.rawValue)
                ]).canonicalJSONString()
            )
            let environment = try fixture.localSchedulerEnvironment()
            let preview = fixture.options(command: .up, dryRun: true)
            let driver = LifecycleLiveDriver(environment: environment, options: preview)
            let previewResult = LifecycleCommandRunner(options: preview, driver: driver).run()
            XCTAssertEqual(previewResult.exitCode, 0, previewResult.standardError)
            let plan = try JSONDecoder().decode(LifecyclePlan.self, from: Data(previewResult.standardOutput.utf8))
            let imageCapability = try fixture.wait { try await fixture.adapter.imageOperationCapabilities() }
            XCTAssertNotEqual(imageCapability.capabilitySHA256, plan.capabilitySHA256)
            let confirmed = fixture.options(command: .up, dryRun: false, confirmation: plan.planSHA256)
            let result = LifecycleCommandRunner(options: confirmed,
                driver: LifecycleLiveDriver(environment: environment, options: confirmed)).run()
            XCTAssertEqual(result.exitCode, 0, result.standardError)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [.create, .start])
            let cache = try fixture.store.contentCache.snapshot(
                providerScope: RuntimeProviderID.appleContainerCLI.rawValue,
                currentTimestamp: hostwrightTimestamp()
            )
            XCTAssertEqual(cache.contents.map(\.digest), [digest])
            XCTAssertTrue(cache.activeLeases.isEmpty)
            XCTAssertEqual(try fixture.store.schedulerAdmissions.activeReservations().first?.status, .committed)
        }
    }

    func testFailedRecreateUpdateRestoresOriginalAdmissionAndConstraints() throws {
        try withFixture { fixture in
            try fixture.wait {
                await fixture.adapter.useAuthoritativeInventory()
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
            }
            let environment = try fixture.localSchedulerEnvironment()
            for command: LifecycleCommandKind in [.up, .update] {
                if command == .update {
                    fixture.manifestSource.replace(fixture.manifestSource.value.replacingOccurrences(
                        of: "cpus: 1", with: "cpus: 2"
                    ) + "    update: {strategy: recreate}\n")
                }
                let preview = fixture.options(command: command, dryRun: true)
                let driver = LifecycleLiveDriver(environment: environment, options: preview)
                let preparation = try driver.prepare(options: preview)
                let compiled = try LifecycleCommandPlanCompiler().compile(options: preview, preparation: preparation)
                if command == .update { try fixture.wait { await fixture.adapter.failNextStart() } }
                let confirmed = fixture.options(command: command, dryRun: false, confirmation: compiled.plan.planSHA256)
                let result = try driver.execute(compiled: compiled, preparation: preparation, options: confirmed)
                XCTAssertEqual(result.status, command == .update ? .compensated : .succeeded, result.recoveryHintRedacted)
            }
            let active = try fixture.store.schedulerAdmissions.activeReservations()
            XCTAssertEqual(active.count, 1)
            XCTAssertEqual(active.first?.status, .committed)
            XCTAssertEqual(active.first?.resources["cpu"], 1)
            let inventory = try fixture.wait { try await fixture.adapter.inventory() }
            XCTAssertEqual(inventory.containers.count, 1)
            XCTAssertEqual(inventory.containers.first?.lifecycle, .running)
        }
    }

    func testCompensatedCreationAndUpdateRetriesAdvanceGeneration() throws {
        for (replacement, replicas) in [(false, 1), (true, 1), (true, 2)] {
            try withFixture { fixture in
                if replicas > 1 {
                    fixture.manifestSource.replace(fixture.manifestSource.value + "    replicas: 2\n")
                }
                try fixture.wait {
                    await fixture.adapter.useAuthoritativeInventory()
                    await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
                }
                var environment = try fixture.localSchedulerEnvironment(capacity: ResourceVector(["cpu": 8, "memory": 8_589_934_592]))
                func run(_ command: LifecycleCommandKind, key: Int, fail: Bool) throws -> (LifecyclePlan, LifecycleSagaExecutionResult) {
                    environment.lifecycleOperationIdempotencyKeySHA256 = String(format: "%064x", key)
                    let preview = fixture.options(command: command, dryRun: true)
                    let driver = LifecycleLiveDriver(environment: environment, options: preview)
                    let preparation = try driver.prepare(options: preview)
                    let compiled = try LifecycleCommandPlanCompiler().compile(options: preview, preparation: preparation)
                    if fail { try fixture.wait { await fixture.adapter.failNextStart() } }
                    let confirmed = fixture.options(command: command, dryRun: false, confirmation: compiled.plan.planSHA256)
                    return (compiled.plan, try driver.execute(compiled: compiled, preparation: preparation, options: confirmed))
                }
                if replacement {
                    XCTAssertEqual(try run(.up, key: 1, fail: false).1.status, .succeeded)
                    fixture.manifestSource.replace(fixture.manifestSource.value.replacingOccurrences(
                        of: "cpus: 1", with: "cpus: 2"
                    ) + "    update: {strategy: recreate}\n")
                }
                let command: LifecycleCommandKind = replacement ? .update : .up
                let failed = try run(command, key: 2, fail: true)
                XCTAssertEqual(failed.1.status, .compensated, failed.1.recoveryHintRedacted)
                XCTAssertEqual(try fixture.store.ownership.loadAll().count, replacement ? replicas : 0)
                let retry = try run(command, key: 3, fail: false)
                XCTAssertEqual(retry.1.status, .succeeded, "replacement \(replacement): \(retry.1.recoveryHintRedacted)")
                let firstGeneration = try XCTUnwrap(failed.0.nodes.filter { $0.action == .create }.map(\.resourceGeneration).max())
                let nextGenerations = retry.0.nodes.filter { $0.action == .create }.map(\.resourceGeneration)
                XCTAssertEqual(nextGenerations.count, replicas)
                XCTAssertTrue(nextGenerations.allSatisfy { $0 > firstGeneration })
                XCTAssertNotEqual(retry.0.planSHA256, failed.0.planSHA256)
            }
        }
    }

    func testPersistedRecoveryReacquiresReleasedLocalAdmission() throws {
        try assertRecoveryAdmission()
    }

    func testPersistedRecoveryPreservesHardConstraintsAfterAdmissionRelease() throws {
        try assertRecoveryAdmission(removeRequiredLabel: true)
    }

    func testPersistedRecoveryUsesIndependentUniqueOperationFence() throws {
        try assertRecoveryAdmission(independentOperationFence: true)
    }

    func testPersistedRecoveryRejectsChangedManifestBeforeAdmission() throws {
        try assertRecoveryAdmission(changeManifest: true)
    }

    private func assertRecoveryAdmission(
        removeRequiredLabel: Bool = false,
        changeManifest: Bool = false,
        independentOperationFence: Bool = false
    ) throws {
        try withFixture { fixture in
            try fixture.wait {
                await fixture.adapter.useAuthoritativeInventory()
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
            }
            fixture.manifestSource.replace(fixture.manifestSource.value + """
                scheduling:
                  requiredAffinity:
                    - key: local-test
                      operator: in
                      values: [qualified]

            """)
            var environment = try fixture.localSchedulerEnvironment(labels: ["local-test": "qualified"])
            let context = try XCTUnwrap(environment.lifecycleScheduler)
            let preview = fixture.options(command: .up, dryRun: true)
            let driver = LifecycleLiveDriver(environment: environment, options: preview)
            let preparation = try driver.prepare(options: preview)
            let compiled = try LifecycleCommandPlanCompiler().compile(options: preview, preparation: preparation)
            let operationKey = String(repeating: "e", count: 64)
            let confirmed = fixture.options(
                command: .up,
                dryRun: false,
                confirmation: compiled.plan.planSHA256
            ).withOperationIdempotencyKeySHA256(
                independentOperationFence ? operationKey : nil
            )
            _ = try LifecycleSchedulerSession.admit(
                context: context, store: fixture.store,
                manifest: ManifestValidator.validated(fixture.manifestSource.value),
                compiled: compiled, preparation: preparation, options: confirmed,
                providerVersion: fixture.wait { try await fixture.adapter.inventory() }.machine.runtimeVersion
            )
            try persistLifecycleProject(fixture: fixture, preparation: preparation)
            let group = try persistLifecycleGroup(
                store: fixture.store,
                plan: compiled.plan,
                status: .interrupted,
                completedNodeKeys: [],
                groupIdempotencyKey: independentOperationFence
                    ? operationKey
                    : nil,
                fencingToken: independentOperationFence
                    ? HostwrightResourceUUID.legacy(
                        kind: "lifecycle-fencing",
                        identifier: operationKey
                    )
                    : nil
            )
            let inventory = try fixture.wait { try await fixture.adapter.inventory() }
            try LifecycleSchedulerSession.reconcile(
                store: fixture.store, projectUUID: preparation.projectResourceUUID,
                providerID: .appleContainerCLI, inventory: inventory
            )
            XCTAssertTrue(try fixture.store.schedulerAdmissions.activeReservations().isEmpty)
            if removeRequiredLabel {
                environment.lifecycleScheduler = LifecycleSchedulerContext(subjectID: context.subjectID) {
                    let snapshot = try context.refresh()
                    return LifecycleSchedulerHostSnapshot(
                        capacity: snapshot.capacity, pressure: snapshot.pressure,
                        configDigest: snapshot.configDigest, profileDigest: snapshot.profileDigest,
                        labels: [:], observedAt: snapshot.observedAt
                    )
                }
            }
            if changeManifest {
                fixture.manifestSource.replace(fixture.manifestSource.value + "# changed after admission\n")
            }
            let result = try LifecyclePersistedRecoveryDriver(environment: environment).execute(
                LifecyclePersistedRecoveryRequest(
                    action: .resume, groupID: group.id, confirmationPlanSHA256: group.planHash,
                    stateStoreConfiguration: StateStoreConfiguration(explicitDatabasePath: fixture.databasePath),
                    timeoutSeconds: 60
                )
            )
            if removeRequiredLabel || changeManifest {
                XCTAssertNotEqual(result.status, .succeeded)
                XCTAssertTrue(try fixture.store.schedulerAdmissions.activeReservations().isEmpty)
                XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
                return
            }
            XCTAssertEqual(result.status, .succeeded, String(describing: result))
            let reservations = try fixture.store.schedulerAdmissions.activeReservations()
            XCTAssertEqual(reservations.count, 1)
            XCTAssertEqual(reservations.first?.status, .committed)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [.create, .start])
        }
    }

    func testPersistedRecoveryWithoutAdmissionCannotActivateRuntime() throws {
        try withFixture { fixture in
            let options = fixture.options(command: .up, dryRun: true)
            let preparation = try fixture.driver(options: options).prepare(options: options)
            let compiled = try LifecycleCommandPlanCompiler().compile(options: options, preparation: preparation)
            try persistLifecycleProject(fixture: fixture, preparation: preparation)
            let group = try persistLifecycleGroup(
                store: fixture.store, plan: compiled.plan, status: .interrupted, completedNodeKeys: []
            )
            let result = try LifecyclePersistedRecoveryDriver(environment: fixture.environment).execute(
                LifecyclePersistedRecoveryRequest(
                    action: .resume, groupID: group.id, confirmationPlanSHA256: group.planHash,
                    stateStoreConfiguration: StateStoreConfiguration(explicitDatabasePath: fixture.databasePath),
                    timeoutSeconds: 60
                )
            )
            XCTAssertNotEqual(result.status, .succeeded)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
        }
    }

    func testLocalSchedulerRunsConfirmedLifecycleAndReleasesCapacity() throws {
        let manifest = """
        version: 3
        project: demo
        imagePolicy: require-digest
        services:
          api:
            image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
            ports:
              - target: 8080
                protocol: tcp

        """
        try withFixture(manifestOverride: manifest) { fixture in
            try fixture.wait {
                await fixture.adapter.useAuthoritativeInventory()
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
            }
            var environment = try fixture.localSchedulerEnvironment()
            for (index, command) in (Array(repeating: [LifecycleCommandKind.up, .restart, .down, .rm], count: 3).flatMap({ $0 })).enumerated() {
                environment.lifecycleOperationIdempotencyKeySHA256 = String(format: "%064x", index + 1)
                let preview = fixture.options(command: command, dryRun: true)
                let previewDriver = LifecycleLiveDriver(environment: environment, options: preview)
                let previewResult = LifecycleCommandRunner(options: preview, driver: previewDriver).run()
                XCTAssertEqual(previewResult.exitCode, 0, previewResult.standardError)
                let plan = try JSONDecoder().decode(LifecyclePlan.self, from: Data(previewResult.standardOutput.utf8))
                let options = fixture.options(command: command, dryRun: false, confirmation: plan.planSHA256)
                let result = LifecycleCommandRunner(
                    options: options, driver: LifecycleLiveDriver(environment: environment, options: options)
                ).run()
                XCTAssertEqual(result.exitCode, 0, "\(command): \(result.standardError)")
                guard result.exitCode == 0 else { return }
                let reservations = try fixture.store.schedulerAdmissions.activeReservations()
                if command == .down || command == .rm {
                    XCTAssertTrue(reservations.isEmpty, "\(command): \(reservations)")
                } else {
                    XCTAssertEqual(reservations.count, 1, "cycle step \(index) \(command): \(result.standardOutput)")
                    let inventory = try fixture.wait { try await fixture.adapter.inventory() }
                    XCTAssertEqual(reservations.first?.status, .committed,
                        "expected: \(String(describing: reservations.first?.runtimeOwnership)); inventory: \(inventory.containers)")
                }
            }
            XCTAssertTrue(try fixture.wait { try await fixture.adapter.inventory() }.containers.isEmpty)
        }
    }

    func testConfirmedRemovalCanRetryFailedDeletionWithoutReactivatingResource() throws {
        let manifest = """
        version: 3
        project: demo
        imagePolicy: require-digest
        services:
          api:
            image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
            ports:
              - target: 8080
                protocol: tcp
        """
        try withFixture(manifestOverride: manifest) { fixture in
            try fixture.wait {
                await fixture.adapter.useAuthoritativeInventory()
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
            }
            var environment = try fixture.localSchedulerEnvironment()
            func run(_ command: LifecycleCommandKind, key: Int) throws -> CLIRunResult {
                environment.lifecycleOperationIdempotencyKeySHA256 = String(format: "%064x", key)
                let preview = fixture.options(command: command, dryRun: true)
                let result = LifecycleCommandRunner(options: preview,
                    driver: LifecycleLiveDriver(environment: environment, options: preview)).run()
                guard result.exitCode == 0 else { return result }
                let plan = try JSONDecoder().decode(LifecyclePlan.self, from: Data(result.standardOutput.utf8))
                let options = fixture.options(command: command, dryRun: false, confirmation: plan.planSHA256)
                return LifecycleCommandRunner(options: options,
                    driver: LifecycleLiveDriver(environment: environment, options: options)).run()
            }
            XCTAssertEqual(try run(.up, key: 1).exitCode, 0)
            XCTAssertEqual(try run(.down, key: 2).exitCode, 0)
            try fixture.wait { await fixture.adapter.setDeletionFailure(true) }
            XCTAssertNotEqual(try run(.rm, key: 3).exitCode, 0)
            let original = try XCTUnwrap(OwnershipAuthorityMetadata.decode(
                from: try XCTUnwrap(fixture.store.ownership.loadAll().first).metadataJSONRedacted))
            let priorID = try XCTUnwrap(original.operationGroupID)
            try fixture.store.withValidatedConnection { connection in
                try connection.run("UPDATE operation_groups SET status = 'interrupted' WHERE id = ?",
                    bindings: [.text(priorID)])
            }
            let before = try fixture.adapterSnapshot().mutations
            XCTAssertNotEqual(try run(.rm, key: 4).exitCode, 0)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, before)
            try fixture.store.withValidatedConnection { connection in
                try connection.run("UPDATE operation_groups SET status = 'failed' WHERE id = ?",
                    bindings: [.text(priorID)])
            }
            XCTAssertNotEqual(try run(.rm, key: 5).exitCode, 0)
            let rebound = try XCTUnwrap(OwnershipAuthorityMetadata.decode(
                from: try XCTUnwrap(fixture.store.ownership.loadAll().first).metadataJSONRedacted))
            XCTAssertEqual(rebound.deletionTimestamp, original.deletionTimestamp)
            XCTAssertEqual(rebound.handoffGeneration, original.handoffGeneration + 1)
            XCTAssertNotEqual(rebound.operationGroupID, original.operationGroupID)
            XCTAssertEqual(Set(rebound.finalizers.map(\.state)), [.releasing])
            try fixture.wait { await fixture.adapter.setDeletionFailure(false) }
            XCTAssertNotEqual(try run(.up, key: 6).exitCode, 0)
            let retry = try run(.rm, key: 7)
            XCTAssertEqual(retry.exitCode, 0, retry.standardError)
            XCTAssertTrue(try fixture.wait { try await fixture.adapter.inventory() }.containers.isEmpty)
        }
    }

    func testExplicitLifecycleIdentityReplaysWithoutDuplicateEffectsDespiteDifferentRequestIdentity() throws {
        try withFixture { fixture in
            try fixture.wait {
                await fixture.adapter.useAuthoritativeInventory()
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
            }
            var environment = try fixture.localSchedulerEnvironment()
            environment.lifecycleOperationIdempotencyKeySHA256 = String(repeating: "a", count: 64)
            let preview = fixture.options(command: .up, dryRun: true)
            let driver = LifecycleLiveDriver(environment: environment, options: preview)
            let preparation = try driver.prepare(options: preview)
            let compiled = try LifecycleCommandPlanCompiler().compile(options: preview, preparation: preparation)
            let options = fixture.options(command: .up, dryRun: false, confirmation: compiled.plan.planSHA256)
                .withOperationIdempotencyKeySHA256(String(repeating: "b", count: 64))
            let first = try driver.execute(compiled: compiled, preparation: preparation, options: options)
            XCTAssertEqual(first.status, .succeeded)
            let persisted = try XCTUnwrap(
                fixture.store.operationGroups.load(id: first.groupID)
            )
            XCTAssertEqual(
                persisted.fencingToken,
                HostwrightResourceUUID.legacy(
                    kind: "lifecycle-fencing",
                    identifier: String(repeating: "b", count: 64)
                )
            )
            XCTAssertTrue(
                compiled.plan.nodes.allSatisfy {
                    $0.fencingToken != persisted.fencingToken
                }
            )
            let mutations = try fixture.adapterSnapshot().mutations
            environment.lifecycleOperationIdempotencyKeySHA256 = String(repeating: "c", count: 64)
            let retry = try LifecycleLiveDriver(environment: environment, options: options)
                .execute(compiled: compiled, preparation: preparation, options: options)
            XCTAssertEqual(retry.status, .alreadySucceeded)
            XCTAssertEqual(retry.groupID, first.groupID)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, mutations)
            XCTAssertEqual(try fixture.store.operationGroups.loadAll().count, 1)
        }
    }

    func testLocalSchedulerCapacityRejectionDoesNotPublishDesiredIntentOrMutate() throws {
        try withFixture { fixture in
            let environment = try fixture.localSchedulerEnvironment(capacity: ResourceVector(["memory": 1]))
            let preview = fixture.options(command: .up, dryRun: true)
            let driver = LifecycleLiveDriver(environment: environment, options: preview)
            let preparation = try driver.prepare(options: preview)
            let compiled = try LifecycleCommandPlanCompiler().compile(options: preview, preparation: preparation)
            let options = fixture.options(command: .up, dryRun: false, confirmation: compiled.plan.planSHA256)
            XCTAssertThrowsError(try driver.execute(compiled: compiled, preparation: preparation, options: options))
            XCTAssertTrue(try fixture.store.desiredStates.loadDesiredServices(projectID: fixture.projectID).isEmpty)
            XCTAssertTrue(try fixture.store.schedulerAdmissions.activeReservations().isEmpty)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
        }
    }

    func testLocalSchedulerRejectsStalePressureBeforeReservationsOrEffects() throws {
        try withFixture { fixture in
            var environment = try fixture.localSchedulerEnvironment()
            let context = try XCTUnwrap(environment.lifecycleScheduler)
            environment.lifecycleScheduler = LifecycleSchedulerContext(subjectID: context.subjectID) {
                let snapshot = try context.refresh()
                return LifecycleSchedulerHostSnapshot(
                    capacity: snapshot.capacity, pressure: snapshot.pressure,
                    configDigest: snapshot.configDigest, profileDigest: snapshot.profileDigest,
                    labels: snapshot.labels, observedAt: Date().addingTimeInterval(-60)
                )
            }
            let preview = fixture.options(command: .up, dryRun: true)
            let driver = LifecycleLiveDriver(environment: environment, options: preview)
            let preparation = try driver.prepare(options: preview)
            let compiled = try LifecycleCommandPlanCompiler().compile(options: preview, preparation: preparation)
            let options = fixture.options(command: .up, dryRun: false, confirmation: compiled.plan.planSHA256)
            XCTAssertThrowsError(try driver.execute(compiled: compiled, preparation: preparation, options: options)) {
                XCTAssertEqual($0 as? SchedulerAdmissionError, .staleInput(field: "lifecycle-host-authority"))
            }
            XCTAssertTrue(try fixture.store.desiredStates.loadDesiredServices(projectID: fixture.projectID).isEmpty)
            XCTAssertTrue(try fixture.store.schedulerAdmissions.activeReservations().isEmpty)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
        }
    }

    func testLocalSchedulerDefersFreshBlockedPressureWithEvidenceBeforeReservationsOrEffects() throws {
        let cases: [(SchedulerPressurePosture, SchedulerHostPressureReasonCode, SchedulerEnergyPosture)] = [
            (.critical, .diskCritical, .balanced),
            (.unavailable, .hostUnavailable, .unknown),
        ]
        for (posture, reason, energy) in cases {
            try withFixture { fixture in
                let environment = try fixture.localSchedulerEnvironment(
                    pressurePosture: posture, pressureReason: reason, energy: energy
                )
                let preview = fixture.options(command: .up, dryRun: true)
                let driver = LifecycleLiveDriver(environment: environment, options: preview)
                let preparation = try driver.prepare(options: preview)
                let compiled = try LifecycleCommandPlanCompiler().compile(options: preview, preparation: preparation)
                let options = fixture.options(command: .up, dryRun: false, confirmation: compiled.plan.planSHA256)
                XCTAssertThrowsError(try driver.execute(compiled: compiled, preparation: preparation, options: options)) {
                    XCTAssertEqual(
                        $0 as? RuntimeAdapterError,
                        .mutationUnavailableByPolicy(
                            "scheduler-pressure-deferred: posture=\(posture.rawValue); reasons=\(reason.rawValue)"
                        )
                    )
                }
                XCTAssertTrue(try fixture.store.desiredStates.loadDesiredServices(projectID: fixture.projectID).isEmpty)
                XCTAssertTrue(try fixture.store.schedulerAdmissions.activeReservations().isEmpty)
                XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
            }
        }
    }

    func testFreshSchedulerWorkloadsBindConfirmedRuntimeIdentityWithoutInventingOwnership() throws {
        try withFixture { fixture in
            let options = fixture.options(command: .up, dryRun: true)
            let preparation = try fixture.driver(options: options).prepare(options: options)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: options, preparation: preparation
            )
            let workloads = try LifecycleSchedulerWorkloads.prepare(
                manifest: ManifestValidator.validated(fixture.environment.readTextFile(fixture.manifestPath)),
                compiled: compiled,
                preparation: preparation,
                options: options,
                subjectID: "authenticated-owner",
                providerVersion: "1.1.0"
            )
            let created = compiled.plan.nodes.filter { $0.action == .create }
            XCTAssertFalse(workloads.isEmpty)
            XCTAssertEqual(workloads.count, created.count)
            for entry in workloads {
                let node = try XCTUnwrap(created.first { $0.resourceUUID == entry.ownership.resourceUUID })
                XCTAssertEqual(entry.ownership.resourceIdentifier, node.resourceIdentifier)
                XCTAssertEqual(entry.ownership.resourceGeneration, Int64(node.resourceGeneration))
                XCTAssertEqual(entry.ownership.projectUUID, preparation.projectResourceUUID)
                XCTAssertEqual(entry.ownership.fencingToken, preparation.planFencingToken)
                XCTAssertEqual(entry.workload.subjectID, "authenticated-owner")
                XCTAssertEqual(entry.workload.projectID, preparation.projectResourceUUID)
                XCTAssertGreaterThan(entry.workload.request["cpu"], 0)
                XCTAssertGreaterThan(entry.workload.request["memory"], 0)
            }
            XCTAssertTrue(try fixture.store.ownership.loadAll().isEmpty)
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
        }
    }

    func testDeferredPreemptionFailsBeforeStateAccessOrRuntimeMutation() throws {
        let manifest = """
        version: 3
        project: demo
        services:
          api:
            image: registry.example/api:latest
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
            scheduling:
              preemption: lower-priority
        """
        try withFixture(manifestOverride: manifest) { fixture in
            var environment = fixture.environment
            environment.localPathResolution = { _ in
                XCTFail("Unsupported scheduling must fail before opening state authority.")
                throw CocoaError(.fileReadUnknown)
            }
            let options = fixture.options(command: .up, dryRun: true)
            XCTAssertThrowsError(
                try LifecycleLiveDriver(environment: environment, options: options)
                    .prepare(options: options)
            ) { error in
                XCTAssertEqual(
                    error as? ManifestSchedulerAdmissionError,
                    .unsupportedRuntimeClaims(["scheduling.preemption"])
                )
            }
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)
            XCTAssertTrue(try fixture.store.ownership.loadAll().isEmpty)
        }
    }

    func testConfirmedMutationFailsClosedWithoutPersistedSchedulerAuthority()
        throws
    {
        let image = "registry.example/api@sha256:\(String(repeating: "a", count: 64))"
        let manifest = """
        version: 3
        project: demo
        imagePolicy: require-digest
        services:
          api:
            image: \(image)
            resources:
              requests:
                cpus: 1
                memory: 512MiB
              limits:
                cpus: 1
                memory: 512MiB

        """

        try withFixture(manifestOverride: manifest) { fixture in
            let dryOptions = fixture.options(command: .up, dryRun: true)
            let dryDriver = LifecycleLiveDriver(
                environment: fixture.environment,
                options: dryOptions
            )
            let preparation = try dryDriver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: preparation
            )
            let confirmed = fixture.options(
                command: .up,
                dryRun: false,
                confirmation: compiled.plan.planSHA256
            )

            XCTAssertThrowsError(
                try LifecycleLiveDriver(
                    environment: fixture.environment,
                    options: confirmed
                ).execute(
                    compiled: compiled,
                    preparation: preparation,
                    options: confirmed
                )
            ) { error in
                XCTAssertTrue(
                    String(describing: error).contains(
                        "scheduler-authority-unavailable"
                    )
                )
            }
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)
            XCTAssertTrue(try fixture.store.ownership.loadAll().isEmpty)
        }
    }

    func testCompletedDependencyUsesZeroExitStartBeforeDependentStart() throws {
        try withFixture(manifestOverride: completedDependencyManifest) { fixture in
            let result = try runConfirmedUp(fixture)

            XCTAssertEqual(result.exitCode, 0, result.standardError)
            let snapshot = try fixture.adapterSnapshot()
            XCTAssertEqual(
                zip(snapshot.mutations, snapshot.completionRequirements)
                    .filter { $0.0 == .start }
                    .map(\.1),
                [true, false]
            )
            XCTAssertEqual(
                try fixture.store.operationGroupSteps.loadAll()
                    .filter { $0.plannedActionType == "completion-checkpoint" }
                    .map(\.status),
                [.started, .succeeded]
            )
        }
    }

    func testFailedCompletionExitCannotSatisfyDependencyOrRecoveryObservation() throws {
        try withFixture(manifestOverride: completedDependencyManifest) { fixture in
            try fixture.wait {
                await fixture.adapter.setCompletionStartFailure(true)
            }
            let result = try runConfirmedUp(fixture)

            XCTAssertNotEqual(result.exitCode, 0)
            let snapshot = try fixture.adapterSnapshot()
            XCTAssertEqual(
                zip(snapshot.mutations, snapshot.completionRequirements)
                    .filter { $0.0 == .start }
                    .map(\.1),
                [true]
            )
            let group = try XCTUnwrap(
                fixture.store.operationGroups.loadAll().first
            )
            XCTAssertEqual(group.status, .failed)
            XCTAssertTrue(group.checkpoint.contains("ambiguous"))
            XCTAssertEqual(
                try fixture.store.operationGroupSteps.loadAll()
                    .filter { $0.plannedActionType == "completion-checkpoint" }
                    .map(\.status),
                [.started, .failed]
            )
        }
    }

    func testDryRunPreparationIsDeterministicAndMutationFree() throws {
        try withFixture { fixture in
            let options = fixture.options(command: .up, dryRun: true)
            let driver = fixture.driver(options: options)

            let first = try driver.prepare(options: options)
            let second = try driver.prepare(options: options)
            let compiler = LifecycleCommandPlanCompiler()
            let firstPlan = try compiler.compile(options: options, preparation: first)
            let secondPlan = try compiler.compile(options: options, preparation: second)

            XCTAssertEqual(first.planFencingToken, second.planFencingToken)
            XCTAssertEqual(first.observationSHA256, second.observationSHA256)
            XCTAssertEqual(first.capabilitySHA256, second.capabilitySHA256)
            XCTAssertEqual(firstPlan.plan.planSHA256, secondPlan.plan.planSHA256)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
            XCTAssertTrue(try fixture.store.operations.loadAll().isEmpty)
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)
            XCTAssertTrue(try fixture.store.operationGroupSteps.loadAll().isEmpty)
            XCTAssertTrue(try fixture.store.ownership.loadAll().isEmpty)
        }
    }

    func testConfirmedCreateReservesAndActivatesStructuredTCPAndUDPPorts()
        throws
    {
        let manifest = """
        version: 3
        project: demo
        imagePolicy: require-digest
        services:
          api:
            image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
            ports:
              - target: 8080
                protocol: tcp
              - target: 5353
                protocol: udp

        """
        try withFixture(manifestOverride: manifest) { fixture in
            let result = try runConfirmedUp(fixture)

            XCTAssertEqual(result.exitCode, 0, result.standardError)
            let records = try fixture.store.networkPorts
                .loadProject(
                    projectUUID:
                        fixture.store.desiredStates.loadProject(
                            id: fixture.projectID
                        ).resourceUUID
                )
            XCTAssertEqual(records.count, 2)
            XCTAssertEqual(
                records.map(\.lifecycleState),
                [.active, .active]
            )
            XCTAssertTrue(
                records.allSatisfy {
                    (49_152...65_535).contains($0.hostPort)
                }
            )
            XCTAssertEqual(
                Set(records.map(\.protocolName)),
                Set([.tcp, .udp])
            )
            XCTAssertTrue(
                records.allSatisfy {
                    $0.observedSHA256 != nil &&
                        $0.finalizerState == .active
                }
            )

            let removePlan = try reviewedPlan(
                fixture,
                command: .rm
            )
            let removeOptions = fixture.options(
                command: .rm,
                dryRun: false,
                confirmation: removePlan.planSHA256
            )
            let removeResult = LifecycleCommandRunner(
                options: removeOptions,
                driver: fixture.driver(options: removeOptions)
            ).run()

            XCTAssertEqual(
                removeResult.exitCode,
                0,
                removeResult.standardError
            )
            XCTAssertEqual(
                try fixture.store.networkPorts.loadProject(
                    projectUUID:
                        fixture.store.desiredStates.loadProject(
                            id: fixture.projectID
                        ).resourceUUID,
                    includeReleased: true
                ).map(\.lifecycleState),
                [.released, .released]
            )
        }
    }

    func testRevalidationRejectsChangedCapabilityAndObservationBeforeMutation() throws {
        try withFixture { fixture in
            let options = fixture.options(command: .up, dryRun: true)
            let driver = fixture.driver(options: options)
            let preparation = try driver.prepare(options: options)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: options,
                preparation: preparation
            )

            try fixture.wait {
                await fixture.adapter.replaceCapability(
                    lifecycleLiveCapability(build: "25F91")
                )
            }

            XCTAssertThrowsError(
                try driver.revalidate(
                    compiled: compiled,
                    preparation: preparation
                )
            ) { error in
                guard case LifecycleCommandRunnerError.confirmationMismatch = error else {
                    return XCTFail("Expected stale confirmation mismatch, got \(error)")
                }
            }
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)
            XCTAssertTrue(try fixture.store.ownership.loadAll().isEmpty)
        }
    }

    func testExecuteRejectsManifestChangedAfterConfirmationBeforePersistenceOrMutation() throws {
        try withFixture { fixture in
            let dryOptions = fixture.options(command: .up, dryRun: true)
            let driver = fixture.driver(options: dryOptions)
            let preparation = try driver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: preparation
            )
            fixture.manifestSource.replace(
                fixture.manifestSource.value.replacingOccurrences(
                    of: "project: demo",
                    with: "project: changed"
                )
            )
            let confirmed = fixture.options(
                command: .up,
                dryRun: false,
                confirmation: compiled.plan.planSHA256
            )

            XCTAssertThrowsError(
                try fixture.driver(options: confirmed).execute(
                    compiled: compiled,
                    preparation: preparation,
                    options: confirmed
                )
            ) { error in
                guard case LifecycleCommandRunnerError.confirmationMismatch =
                    error else {
                    return XCTFail("Expected manifest confirmation mismatch, got \(error)")
                }
            }
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)
            XCTAssertTrue(try fixture.store.ownership.loadAll().isEmpty)
        }
    }

    func testProbeAndHookRuntimeLimitsFailBeforeAnyMutation() throws {
        let image = "registry.example/api@sha256:\(String(repeating: "a", count: 64))"
        let hookArguments = Array(repeating: "\"argument\"", count: 129)
            .joined(separator: ", ")
        let manifests = [
            """
            version: 3
            project: demo
            imagePolicy: require-digest
            services:
              api:
                image: \(image)
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}
                hooks:
                  postStart:
                    exec: [\(hookArguments)]

            """,
            """
            version: 3
            project: demo
            imagePolicy: require-digest
            services:
              api:
                image: \(image)
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}
                probes:
                  startup:
                    exec: ["/bin/true"]
                    timeout: 31s

            """
        ]

        for manifest in manifests {
            try withFixture(manifestOverride: manifest) { fixture in
                let dryOptions = fixture.options(command: .up, dryRun: true)
                let dryDriver = fixture.driver(options: dryOptions)
                let preparation = try dryDriver.prepare(options: dryOptions)
                let compiled = try LifecycleCommandPlanCompiler().compile(
                    options: dryOptions,
                    preparation: preparation
                )
                let confirmed = fixture.options(
                    command: .up,
                    dryRun: false,
                    confirmation: compiled.plan.planSHA256
                )
                let result = LifecycleCommandRunner(
                    options: confirmed,
                    driver: fixture.driver(options: confirmed)
                ).run()

                XCTAssertNotEqual(result.exitCode, 0)
                XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
                XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)
                XCTAssertTrue(try fixture.store.ownership.loadAll().isEmpty)
            }
        }
    }

    func testRestartPolicyKeysAreReplicaScoped() {
        let first = RuntimeServiceIdentity(
            projectName: "demo",
            serviceName: "worker",
            instanceName: "replica-1"
        )
        let second = RuntimeServiceIdentity(
            projectName: "demo",
            serviceName: "worker",
            instanceName: "replica-2"
        )

        XCTAssertEqual(lifecycleRestartPolicyKey(for: first), "worker/replica-1")
        XCTAssertEqual(lifecycleRestartPolicyKey(for: second), "worker/replica-2")
        XCTAssertNotEqual(
            lifecycleRestartPolicyKey(for: first),
            lifecycleRestartPolicyKey(for: second)
        )
    }

    func testConfirmedCreatePersistsIntentAndExactOwnershipWithoutPersistingSecret() throws {
        let secretValue = "phase04-secret-\(UUID().uuidString)"
        let secretStore = RecordingLifecycleSecretStore(value: secretValue)
        try withFixture(secretStore: secretStore, includesSecret: true) { fixture in
            let plan = try reviewedPlan(fixture, command: .up)
            let confirmedOptions = fixture.options(
                command: .up,
                dryRun: false,
                confirmation: plan.planSHA256
            )
            let result = LifecycleCommandRunner(
                options: confirmedOptions,
                driver: fixture.driver(options: confirmedOptions)
            ).run()

            XCTAssertEqual(result.exitCode, 0, result.standardError)
            let snapshot = try fixture.adapterSnapshot()
            XCTAssertEqual(snapshot.mutations, [.create, .start])
            XCTAssertTrue(snapshot.intentWasPresentBeforeEveryMutation)
            XCTAssertEqual(snapshot.createdSecretValues, [secretValue])
            XCTAssertEqual(secretStore.readCount, 2)

            let ownership = try XCTUnwrap(fixture.store.ownership.loadAll().first)
            let createNode = try XCTUnwrap(
                plan.nodes.first { $0.action == .create }
            )
            XCTAssertEqual(ownership.resourceUUID, createNode.resourceUUID)
            XCTAssertEqual(ownership.resourceGeneration, createNode.resourceGeneration)
            XCTAssertEqual(
                ownership.projectResourceUUID,
                plan.projectResourceUUID
            )
            XCTAssertEqual(
                ownership.runtimeAdapter,
                RuntimeProviderID.appleContainerCLI.rawValue
            )
            XCTAssertEqual(ownership.providerGeneration, 1)

            let groups = try fixture.store.operationGroups.loadAll()
            XCTAssertEqual(groups.count, 1)
            XCTAssertEqual(groups.first?.planHash, plan.planSHA256)
            XCTAssertEqual(groups.first?.status, .succeeded)
            XCTAssertFalse(groups.first?.intentJSONRedacted.isEmpty ?? true)
            let imageLocks = try fixture.store.imageDigestLocks.load(
                projectID: fixture.projectID
            )
            XCTAssertEqual(
                imageLocks.map(\.stateKind),
                [.desired, .observed]
            )
            XCTAssertEqual(
                Set(imageLocks.map(\.planSHA256)),
                [plan.planSHA256]
            )
            XCTAssertEqual(
                imageLocks.map(\.lock.descriptorDigest),
                Array(
                    repeating:
                        "sha256:\(String(repeating: "a", count: 64))",
                    count: 2
                )
            )
            let status = HostwrightCLI.run(
                arguments: [
                    "status",
                    fixture.manifestPath,
                    "--state-db",
                    fixture.databasePath,
                    "--runtime-provider",
                    "apple-cli",
                    "--output",
                    "json"
                ],
                environment: fixture.environment
            )
            XCTAssertEqual(status.exitCode, 0, status.standardError)
            let statusObject = try XCTUnwrap(
                JSONSerialization.jsonObject(
                    with: Data(status.standardOutput.utf8)
                ) as? [String: Any]
            )
            let statusLocks = try XCTUnwrap(
                statusObject["imageDigestLocks"]
                    as? [[String: Any]]
            )
            XCTAssertEqual(statusLocks.count, 2)
            XCTAssertEqual(
                Set(statusLocks.compactMap {
                    $0["state"] as? String
                }),
                ["desired", "observed"]
            )
            XCTAssertFalse(status.standardOutput.contains(secretValue))
            XCTAssertFalse(try fixture.stateBytesContain(secretValue))
        }
    }

    func testFirstConfirmedNetworkRunPersistsExactProjectProviderBindingBeforeMutation()
        throws
    {
        let manifest = """
        version: 3
        project: demo
        imagePolicy: require-digest
        networks:
          backend: {}
        services:
          api:
            image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}

        """
        try withFixture(manifestOverride: manifest) { fixture in
            let result = try runConfirmedUp(fixture)

            XCTAssertTrue(
                result.standardError.contains(
                    lifecycleLiveNetworkMutationBoundary
                ),
                result.standardError
            )
            let snapshot = try fixture.adapterSnapshot()
            XCTAssertEqual(snapshot.networkCreateAttempts.count, 1)
            let attempt = try XCTUnwrap(snapshot.networkCreateAttempts.first)
            XCTAssertEqual(
                attempt.project.resourceUUID,
                attempt.context.projectResourceUUID
            )
            XCTAssertEqual(
                attempt.project.mutationProvider,
                attempt.context.providerID.rawValue
            )
            XCTAssertEqual(
                attempt.project.providerGeneration,
                attempt.context.providerGeneration
            )
        }
    }

    func testProjectDNSRefreshObservationUsesFreshReplicaOwnershipHints()
        throws
    {
        let manifest = """
        version: 3
        project: demo
        imagePolicy: require-digest
        networks:
          backend: {}
        services:
          api:
            image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
            replicas: 2
            networks:
              - backend

        """
        try withFixture(manifestOverride: manifest) { fixture in
            let options = fixture.options(command: .up, dryRun: true)
            let preparation = try fixture.driver(options: options)
                .prepare(options: options)
            XCTAssertTrue(preparation.resourceBindings.isEmpty)
            XCTAssertTrue(
                preparation.desiredState.ownedResourceHints.isEmpty
            )
            try fixture.store.desiredStates.saveManifestSnapshot(
                projectID: preparation.projectID,
                manifestPath: fixture.manifestPath,
                manifestHash: preparation.manifestSHA256,
                desiredGeneration: preparation.providerGeneration,
                manifest: try ManifestValidator.validated(manifest),
                timestamp: "2026-07-26T12:00:00Z",
                mutationProvider: preparation.providerID.rawValue
            )
            XCTAssertEqual(
                try fixture.store.desiredStates.loadProject(
                    id: preparation.projectID
                ).resourceUUID,
                preparation.projectResourceUUID
            )

            let expected = try preparation.desiredState.services.map {
                service -> RuntimeOwnedResourceHint in
                let resourceUUID = HostwrightResourceUUID.generate()
                let fence = HostwrightResourceUUID.generate()
                let ownership = try addOwnership(
                    store: fixture.store,
                    id: HostwrightResourceUUID.generate(),
                    projectID: preparation.projectID,
                    serviceName: service.logicalServiceName,
                    resourceIdentifier:
                        service.identity.managedResourceIdentifier,
                    resourceUUID: resourceUUID,
                    projectResourceUUID:
                        preparation.projectResourceUUID,
                    fencingToken: fence
                )
                return RuntimeOwnedResourceHint(
                    resourceIdentifier:
                        service.identity.managedResourceIdentifier,
                    identity: service.identity,
                    identityVersion:
                        RuntimeManagedResourceIdentity.currentVersion,
                    ownership: ownership
                )
            }.sorted { $0.resourceIdentifier < $1.resourceIdentifier }

            _ = try fixture.wait {
                try await lifecycleProjectDNSRefreshObservation(
                    adapter: fixture.adapter,
                    preparation: preparation,
                    store: fixture.store
                )
            }

            XCTAssertEqual(
                try fixture.adapterSnapshot()
                    .observationDesiredStates.last?.ownedResourceHints,
                expected
            )
            XCTAssertEqual(
                Set(expected.map(\.identity)),
                Set(preparation.desiredState.services.map(\.identity))
            )
            XCTAssertEqual(expected.count, 2)
        }
    }

    func testConfirmedUpReplacesMissingOwnedRuntimeAtNextGeneration() throws {
        try withFixture { fixture in
            XCTAssertEqual(try runConfirmedUp(fixture).exitCode, 0)
            let original = try XCTUnwrap(
                fixture.store.ownership.loadAll().first
            )
            try fixture.wait {
                await fixture.adapter.setStrictOwnedHintFences(true)
                await fixture.adapter.removeRuntimeResource(
                    resourceUUID: original.resourceUUID
                )
            }

            let plan = try reviewedPlan(fixture, command: .up)
            let replacementNodes = plan.nodes.filter {
                $0.resourceUUID == original.resourceUUID
            }
            XCTAssertEqual(
                Set(replacementNodes.map(\.resourceGeneration)),
                [original.resourceGeneration + 1]
            )
            let confirmed = fixture.options(
                command: .up,
                dryRun: false,
                confirmation: plan.planSHA256
            )
            let result = LifecycleCommandRunner(
                options: confirmed,
                driver: fixture.driver(options: confirmed)
            ).run()

            XCTAssertEqual(result.exitCode, 0, result.standardError)
            let replacement = try XCTUnwrap(
                fixture.store.ownership.loadAll().first {
                    $0.resourceUUID == original.resourceUUID
                }
            )
            XCTAssertEqual(
                replacement.resourceGeneration,
                original.resourceGeneration + 1
            )
            XCTAssertEqual(
                try fixture.adapterSnapshot().mutations,
                [.create, .start, .create, .start]
            )
        }
    }

    func testExactFailedSafeHoldResumesMissingRuntimeReplacement() throws {
        try withFixture { fixture in
            XCTAssertEqual(try runConfirmedUp(fixture).exitCode, 0)
            let original = try XCTUnwrap(
                fixture.store.ownership.loadAll().first
            )
            try fixture.wait {
                await fixture.adapter.setStrictOwnedHintFences(true)
                await fixture.adapter.removeRuntimeResource(
                    resourceUUID: original.resourceUUID
                )
            }

            let dryOptions = fixture.options(command: .up, dryRun: true)
            let dryDriver = fixture.driver(options: dryOptions)
            let preparation = try dryDriver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: preparation
            )
            try fixture.wait {
                await fixture.adapter.failNextObservation()
            }
            let confirmed = fixture.options(
                command: .up,
                dryRun: false,
                confirmation: compiled.plan.planSHA256
            )
            let first = try fixture.driver(options: confirmed).execute(
                compiled: compiled,
                preparation: preparation,
                options: confirmed
            )
            XCTAssertEqual(first.status, .safeHold)
            let failed = try XCTUnwrap(
                fixture.store.operationGroups.load(id: first.groupID)
            )
            XCTAssertEqual(failed.status, .failed)
            XCTAssertTrue(
                failed.metadataJSONRedacted.contains(#""result":"safe-hold""#)
            )

            let resumed = try LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            ).execute(
                LifecyclePersistedRecoveryRequest(
                    action: .resume,
                    groupID: failed.id,
                    confirmationPlanSHA256: failed.planHash,
                    stateStoreConfiguration: StateStoreConfiguration(
                        explicitDatabasePath: fixture.databasePath
                    ),
                    timeoutSeconds: 60
                )
            )

            XCTAssertEqual(resumed.status, .succeeded)
            let replacement = try XCTUnwrap(
                fixture.store.ownership.loadAll().first {
                    $0.resourceUUID == original.resourceUUID
                }
            )
            XCTAssertEqual(
                replacement.resourceGeneration,
                original.resourceGeneration + 1
            )
            XCTAssertEqual(
                try fixture.adapterSnapshot().mutations,
                [.create, .start, .create, .start]
            )
        }
    }

    func testCompletedAutomaticCompensationRestoresHealthyDesiredState() throws {
        let secretValue = "phase04-recovery-secret-\(UUID().uuidString)"
        let secretStore = RecordingLifecycleSecretStore(value: secretValue)
        try withFixture(
            secretStore: secretStore,
            includesSecret: true
        ) { fixture in
            XCTAssertEqual(try runConfirmedUp(fixture).exitCode, 0)
            let healthyProject = try fixture.store.desiredStates.loadProject(
                id: fixture.projectID
            )
            let healthyServices = try fixture.store.desiredStates
                .loadDesiredServices(projectID: fixture.projectID)
            fixture.manifestSource.replace(
                fixture.manifestSource.value.replacingOccurrences(
                    of: "    image: registry.example/api@sha256:",
                    with:
                        "    labels:\n" +
                        "      phase: candidate\n" +
                        "    image: registry.example/api@sha256:"
                )
            )

            let dryOptions = fixture.options(command: .update, dryRun: true)
            let dryDriver = fixture.driver(options: dryOptions)
            let preparation = try dryDriver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: preparation
            )
            XCTAssertNotEqual(
                compiled.plan.manifestSHA256,
                healthyProject.manifestHash
            )
            try fixture.wait {
                await fixture.adapter.failNextStart()
            }
            let confirmed = fixture.options(
                command: .update,
                dryRun: false,
                confirmation: compiled.plan.planSHA256
            )

            let result = try fixture.driver(options: confirmed).execute(
                compiled: compiled,
                preparation: preparation,
                options: confirmed
            )

            XCTAssertEqual(result.status, .compensated)
            XCTAssertEqual(
                try fixture.store.desiredStates.loadProject(
                    id: fixture.projectID
                ),
                healthyProject
            )
            XCTAssertEqual(
                try fixture.store.desiredStates.loadDesiredServices(
                    projectID: fixture.projectID
                ),
                healthyServices
            )
            let group = try XCTUnwrap(
                fixture.store.operationGroups.loadAll().first {
                    $0.planHash == compiled.plan.planSHA256
                }
            )
            XCTAssertEqual(group.status, .failed)
            XCTAssertEqual(group.checkpoint, "compensated")
            XCTAssertNotNil(
                try LifecyclePersistedIntentCodec
                    .decodeRecoveryStateJSONRedacted(
                        group.intentJSONRedacted
                    )
            )
            XCTAssertFalse(group.intentJSONRedacted.contains(secretValue))
            XCTAssertFalse(try fixture.stateBytesContain(secretValue))
        }
    }

    func testMissingSecretInLaterServiceFailsBeforeAnyProjectMutation() throws {
        let secretStore = FailingLifecycleSecretStore(
            diagnostic: "credential=must-not-leak"
        )
        let image = "registry.example/api@sha256:\(String(repeating: "a", count: 64))"
        let manifest = """
        version: 3
        project: demo
        imagePolicy: require-digest
        services:
          first:
            image: \(image)
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
          later:
            image: \(image)
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
            secretEnv:
              API_TOKEN: keychain://hostwright.tests/missing-token

        """
        try withFixture(
            secretStore: secretStore,
            manifestOverride: manifest
        ) { fixture in
            let plan = try reviewedPlan(fixture, command: .up)
            let confirmedOptions = fixture.options(
                command: .up,
                dryRun: false,
                confirmation: plan.planSHA256
            )
            let result = LifecycleCommandRunner(
                options: confirmedOptions,
                driver: fixture.driver(options: confirmedOptions)
            ).run()

            XCTAssertNotEqual(result.exitCode, 0)
            XCTAssertTrue(result.standardError.contains("Configured secret"))
            XCTAssertFalse(result.standardError.contains("must-not-leak"))
            XCTAssertEqual(secretStore.readCount, 1)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)
        }
    }

    func testInvalidLaterServiceFailsBeforeAnyProjectMutation() throws {
        let image = "registry.example/api@sha256:\(String(repeating: "a", count: 64))"
        let manifest = """
        version: 3
        project: demo
        imagePolicy: require-digest
        services:
          first:
            image: \(image)
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
          later:
            image: \(image)
            resources:
              requests: {cpus: 1, memory: 512MiB}
              limits: {cpus: 1, memory: 512MiB}
            ports:
              - "80:8080"

        """
        try withFixture(manifestOverride: manifest) { fixture in
            let options = fixture.options(
                command: .up,
                dryRun: true
            )
            let result = LifecycleCommandRunner(
                options: options,
                driver: fixture.driver(options: options)
            ).run()

            XCTAssertNotEqual(result.exitCode, 0)
            XCTAssertTrue(
                result.standardError.contains("1024"),
                result.standardError
            )
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)
        }
    }

    func testUnmanagedNameCollisionFailsBeforeMutation() throws {
        try withFixture(unmanagedCollision: true) { fixture in
            let options = fixture.options(command: .up, dryRun: true)
            let result = LifecycleCommandRunner(
                options: options,
                driver: fixture.driver(options: options)
            ).run()

            XCTAssertNotEqual(result.exitCode, 0)
            XCTAssertTrue(
                result.standardError.lowercased().contains("collision"),
                result.standardError
            )
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
            XCTAssertTrue(try fixture.store.operationGroups.loadAll().isEmpty)
            XCTAssertTrue(try fixture.store.ownership.loadAll().isEmpty)
        }
    }

    func testRemoveDeletesOnlyExactRuntimeAndOwnershipRecord() throws {
        try withFixture(existingManagedResource: true) { fixture in
            let targetBefore = try XCTUnwrap(
                fixture.store.ownership.loadAll().first {
                    $0.projectID == fixture.projectID
                }
            )
            let sentinelBefore = try XCTUnwrap(
                fixture.store.ownership.loadAll().first {
                    $0.serviceName == "keep"
                }
            )
            let dryOptions = fixture.options(command: .rm, dryRun: true)
            let dryDriver = fixture.driver(options: dryOptions)
            let dryPreparation = try dryDriver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: dryPreparation
            )
            let confirmedOptions = fixture.options(
                command: .rm,
                dryRun: false,
                confirmation: compiled.plan.planSHA256
            )
            let result = LifecycleCommandRunner(
                options: confirmedOptions,
                driver: fixture.driver(options: confirmedOptions)
            ).run()

            XCTAssertEqual(result.exitCode, 0, result.standardError)
            let remaining = try fixture.store.ownership.loadAll()
            XCTAssertFalse(remaining.contains { $0.resourceUUID == targetBefore.resourceUUID })
            XCTAssertTrue(remaining.contains { $0 == sentinelBefore })
            let snapshot = try fixture.adapterSnapshot()
            XCTAssertEqual(snapshot.mutations, [.stop, .remove])
            XCTAssertFalse(snapshot.resourceUUIDs.contains(targetBefore.resourceUUID))
            XCTAssertTrue(snapshot.resourceUUIDs.contains(sentinelBefore.resourceUUID))
        }
    }

    func testRemoveAcceptsImmutableRuntimeFenceAfterStateFenceAdvance()
        throws
    {
        try withFixture(existingManagedResource: true) { fixture in
            let target = try XCTUnwrap(
                fixture.store.ownership.loadAll().first {
                    $0.projectID == fixture.projectID &&
                        $0.serviceName == "api"
                }
            )
            let priorOperationFence = HostwrightResourceUUID.legacy(
                kind: "prior-lifecycle-operation",
                identifier: target.resourceUUID
            )
            XCTAssertNotNil(
                try fixture.store.ownership.advanceFencingToken(
                    resourceIdentifier: target.resourceIdentifier,
                    runtimeAdapter: target.runtimeAdapter,
                    expectedResourceUUID: target.resourceUUID,
                    expectedFencingToken: target.fencingToken,
                    newFencingToken: priorOperationFence,
                    observedAt: "2026-07-23T12:00:01Z"
                )
            )
            try fixture.wait {
                await fixture.adapter
                    .setPreserveExistingOwnershipFenceOnMutation(true)
            }
            let plan = try reviewedPlan(fixture, command: .rm)
            let confirmed = fixture.options(
                command: .rm,
                dryRun: false,
                confirmation: plan.planSHA256
            )

            let result = LifecycleCommandRunner(
                options: confirmed,
                driver: fixture.driver(options: confirmed)
            ).run()

            XCTAssertEqual(result.exitCode, 0, result.standardError)
            XCTAssertFalse(
                try fixture.store.ownership.loadAll().contains {
                    $0.resourceUUID == target.resourceUUID
                }
            )
            XCTAssertEqual(
                try fixture.adapterSnapshot().mutations,
                [.stop, .remove]
            )
        }
    }

    func testRemoveAcceptsStructuredMissingPlaceholderAfterExactDeletion()
        throws
    {
        try withFixture(existingManagedResource: true) { fixture in
            try fixture.wait {
                await fixture.adapter.setIncludeMissingDesiredServices(true)
            }
            let target = try XCTUnwrap(
                fixture.store.ownership.loadAll().first {
                    $0.projectID == fixture.projectID
                }
            )
            let plan = try reviewedPlan(fixture, command: .rm)
            let confirmed = fixture.options(
                command: .rm,
                dryRun: false,
                confirmation: plan.planSHA256
            )
            let result = LifecycleCommandRunner(
                options: confirmed,
                driver: fixture.driver(options: confirmed)
            ).run()

            XCTAssertEqual(result.exitCode, 0, result.standardError)
            XCTAssertFalse(
                try fixture.store.ownership.loadAll().contains {
                    $0.resourceUUID == target.resourceUUID
                }
            )
            XCTAssertEqual(
                try fixture.adapterSnapshot().mutations,
                [.stop, .remove]
            )
        }
    }

    func testRemoveRefusesSuccessWhenRuntimeStillKeepsExactResourceUnderPriorFence() throws {
        try withFixture(existingManagedResource: true) { fixture in
            let targetBefore = try XCTUnwrap(
                fixture.store.ownership.loadAll().first {
                    $0.projectID == fixture.projectID
                }
            )
            let dryOptions = fixture.options(command: .rm, dryRun: true)
            let dryDriver = fixture.driver(options: dryOptions)
            let dryPreparation = try dryDriver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: dryPreparation
            )
            try fixture.wait {
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(
                    true
                )
                await fixture.adapter.setIgnoreRemoveMutation(true)
            }

            let confirmedOptions = fixture.options(
                command: .rm,
                dryRun: false,
                confirmation: compiled.plan.planSHA256
            )
            let result = LifecycleCommandRunner(
                options: confirmedOptions,
                driver: fixture.driver(options: confirmedOptions)
            ).run()

            XCTAssertNotEqual(result.exitCode, 0)
            let snapshot = try fixture.adapterSnapshot()
            XCTAssertEqual(snapshot.mutations, [.stop, .remove])
            XCTAssertTrue(snapshot.resourceUUIDs.contains(targetBefore.resourceUUID))
            XCTAssertTrue(
                try fixture.store.ownership.loadAll().contains {
                    $0.resourceIdentifier == targetBefore.resourceIdentifier
                }
            )
        }
    }

    func testRunPersistsEphemeralOwnershipForExactNormalRemove() throws {
        try withFixture { fixture in
            let runDryOptions = fixture.options(command: .run, dryRun: true)
            let runDryDriver = fixture.driver(options: runDryOptions)
            let runPreparation = try runDryDriver.prepare(options: runDryOptions)
            let runCompiled = try LifecycleCommandPlanCompiler().compile(
                options: runDryOptions,
                preparation: runPreparation
            )
            let runConfirmedOptions = fixture.options(
                command: .run,
                dryRun: false,
                confirmation: runCompiled.plan.planSHA256
            )
            let runResult = LifecycleCommandRunner(
                options: runConfirmedOptions,
                driver: fixture.driver(options: runConfirmedOptions)
            ).run()

            XCTAssertEqual(runResult.exitCode, 0, runResult.standardError)
            let runRecord = try XCTUnwrap(fixture.store.ownership.loadAll().first)
            let runServiceName = try XCTUnwrap(
                runCompiled.plan.nodes.first?.serviceName
            )
            XCTAssertTrue(
                runServiceName.range(
                    of: #"run-[a-f0-9]{12}$"#,
                    options: .regularExpression
                ) != nil
            )
            XCTAssertEqual(
                runRecord.resourceIdentifier,
                runCompiled.plan.nodes.first?.resourceIdentifier
            )

            let removeDryOptions = fixture.options(command: .rm, dryRun: true)
            let removeDryDriver = fixture.driver(options: removeDryOptions)
            let removePreparation = try removeDryDriver.prepare(
                options: removeDryOptions
            )
            XCTAssertEqual(
                removePreparation.resourceBindings.map(\.resourceUUID),
                [runRecord.resourceUUID]
            )
            let removeCompiled = try LifecycleCommandPlanCompiler().compile(
                options: removeDryOptions,
                preparation: removePreparation
            )
            XCTAssertEqual(
                removeCompiled.plan.nodes.map(\.action),
                [.delete]
            )
            XCTAssertTrue(
                removeCompiled.plan.nodes.allSatisfy {
                    $0.resourceUUID == runRecord.resourceUUID
                }
            )
            let removeConfirmedOptions = fixture.options(
                command: .rm,
                dryRun: false,
                confirmation: removeCompiled.plan.planSHA256
            )
            let removeResult = LifecycleCommandRunner(
                options: removeConfirmedOptions,
                driver: fixture.driver(options: removeConfirmedOptions)
            ).run()

            XCTAssertEqual(removeResult.exitCode, 0, removeResult.standardError)
            XCTAssertTrue(try fixture.store.ownership.loadAll().isEmpty)
            XCTAssertEqual(
                try fixture.adapterSnapshot().mutations,
                [.create, .start, .remove]
            )
            XCTAssertTrue(try fixture.adapterSnapshot().resourceUUIDs.isEmpty)
        }
    }

    func testPersistedRecoveryRefusesUnknownCheckpointBeforeMutation() throws {
        try withFixture { fixture in
            let dryOptions = fixture.options(command: .up, dryRun: true)
            let liveDriver = fixture.driver(options: dryOptions)
            let preparation = try liveDriver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: preparation
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: compiled.plan,
                status: .interrupted,
                completedNodeKeys: [],
                terminalCheckpoint: "unknown-future-checkpoint"
            )

            XCTAssertThrowsError(
                try LifecyclePersistedRecoveryDriver(
                    environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
                ).execute(
                    LifecyclePersistedRecoveryRequest(
                        action: .resume,
                        groupID: sourceGroup.id,
                        confirmationPlanSHA256: compiled.plan.planSHA256,
                        stateStoreConfiguration: StateStoreConfiguration(
                            explicitDatabasePath: fixture.databasePath
                        ),
                        timeoutSeconds: 60
                    )
                )
            ) { error in
                guard case let LifecyclePersistedRecoveryError.safeHold(hold) =
                        error else {
                    return XCTFail("Expected an exact recovery safe hold, got \(error).")
                }
                XCTAssertEqual(hold.schemaVersion, 1)
                XCTAssertEqual(hold.reasonCode, .planningIncomplete)
                XCTAssertTrue(hold.affectedNodeKeys.isEmpty)
            }
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
            XCTAssertEqual(
                try fixture.store.operationGroups.load(id: sourceGroup.id)?
                    .checkpoint,
                "unknown-future-checkpoint"
            )
        }
    }

    func testPersistedRecoveryResumeUsesExactInterruptedSaga() throws {
        try withFixture { fixture in
            let dryOptions = fixture.options(command: .up, dryRun: true)
            let liveDriver = fixture.driver(options: dryOptions)
            let preparation = try liveDriver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: preparation
            )
            try persistLifecycleProject(
                fixture: fixture,
                preparation: preparation
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: compiled.plan,
                status: .interrupted,
                completedNodeKeys: []
            )
            XCTAssertEqual(sourceGroup.planHash, compiled.plan.planSHA256)
            let persistedPlan = try LifecyclePersistedIntentCodec.decode(
                sourceGroup.intentJSONRedacted
            )
            XCTAssertEqual(persistedPlan.planSHA256, sourceGroup.planHash)
            XCTAssertTrue(
                persistedPlan.nodes.allSatisfy {
                    $0.fencingToken == sourceGroup.fencingToken
                }
            )

            let result = try LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            ).execute(
                LifecyclePersistedRecoveryRequest(
                    action: .resume,
                    groupID: sourceGroup.id,
                    confirmationPlanSHA256: compiled.plan.planSHA256,
                    stateStoreConfiguration: StateStoreConfiguration(
                        explicitDatabasePath: fixture.databasePath
                    ),
                    timeoutSeconds: 60
                )
            )
            XCTAssertEqual(
                result.status,
                .succeeded,
                result.recoveryHintRedacted
            )
            XCTAssertEqual(result.groupID, sourceGroup.id)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [.create, .start])
        }
    }

    func testPersistedRecoveryClaimsExactHandoffAfterReobservation() throws {
        try withFixture { fixture in
            let dryOptions = fixture.options(command: .up, dryRun: true)
            let liveDriver = fixture.driver(options: dryOptions)
            let preparation = try liveDriver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: preparation
            )
            try persistLifecycleProject(
                fixture: fixture,
                preparation: preparation
            )
            try appendSupplyChainNotRequiredMarkers(
                store: fixture.store,
                plan: compiled.plan
            )
            let node = try XCTUnwrap(compiled.plan.nodes.first)
            let groupID = HostwrightResourceUUID.legacy(
                kind: "expired-recovery-source-group",
                identifier: compiled.plan.planSHA256
            )
            let operationID = HostwrightResourceUUID.legacy(
                kind: "expired-recovery-source-operation",
                identifier: groupID
            )
            XCTAssertNotNil(
                try fixture.store.operationGroups.acquire(
                    OperationGroupRecord(
                        id: groupID,
                        operationID: operationID,
                        groupKind: "lifecycle-v1",
                        projectID: compiled.plan.projectID,
                        serviceName: nil,
                        plannedActionType: compiled.plan.command.rawValue,
                        status: .active,
                        groupIdempotencyKey: compiled.plan.planSHA256,
                        planHash: compiled.plan.planSHA256,
                        checkpoint: "\(node.key):effect-pending",
                        lockOwner: "terminated-recovery-test",
                        lockExpiresAt: "2000-01-01T00:10:00Z",
                        rollbackAvailable: true,
                        manualRecoveryHintRedacted: "",
                        createdAt: "2000-01-01T00:00:00Z",
                        updatedAt: "2000-01-01T00:00:00Z",
                        metadataJSONRedacted: "{}",
                        fencingToken: node.fencingToken,
                        intentJSONRedacted:
                            try LifecyclePersistedIntentCodec.encode(
                                compiled.plan
                            ),
                        compensationJSONRedacted: "[]",
                        verificationJSONRedacted:
                            #"{"checkpoint":"effect-pending"}"#
                    ),
                    currentTimestamp: "2000-01-01T00:00:00Z"
                ).acquired
            )
            try fixture.store.operationGroupSteps.append(
                OperationGroupStepRecord(
                    id: HostwrightResourceUUID.generate(),
                    groupID: groupID,
                    stepKey: node.key,
                    direction: .forward,
                    plannedActionType: node.action.rawValue,
                    serviceName: node.serviceName,
                    resourceIdentifier: node.resourceIdentifier,
                    stepIdempotencyKey:
                        "\(node.idempotencyKey):forward:1",
                    status: .started,
                    startedAt: "2000-01-01T00:00:00Z",
                    updatedAt: "2000-01-01T00:00:00Z",
                    finishedAt: nil,
                    lastErrorRedacted: nil,
                    manualRecoveryHintRedacted: "",
                    metadataJSONRedacted: #"{"attempt":1}"#
                ),
                expectedFencingToken: node.fencingToken
            )
            let handedOff = try fixture.store.operationGroups
                .handoffExpiredActive(
                    groupID: groupID,
                    expectedPlanHash: compiled.plan.planSHA256,
                    expectedFencingToken: node.fencingToken,
                    expectedLockOwner: "terminated-recovery-test",
                    expectedLockExpiresAt: "2000-01-01T00:10:00Z",
                    newLockOwner: "hostwright-recovery-resume",
                    newLockExpiresAt: "2099-01-01T00:10:00Z",
                    currentTimestamp: "2000-01-01T00:11:00Z"
                )
            XCTAssertEqual(
                handedOff.lockOwner,
                "hostwright-recovery-resume"
            )

            let result = try LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            ).execute(
                LifecyclePersistedRecoveryRequest(
                    action: .resume,
                    groupID: groupID,
                    confirmationPlanSHA256: compiled.plan.planSHA256,
                    stateStoreConfiguration: StateStoreConfiguration(
                        explicitDatabasePath: fixture.databasePath
                    ),
                    timeoutSeconds: 60
                )
            )

            XCTAssertEqual(result.status, .succeeded)
            XCTAssertNil(
                try fixture.store.operationGroups.load(id: groupID)?
                    .lockOwner
            )
            XCTAssertEqual(
                try fixture.adapterSnapshot().mutations,
                [.create, .start]
            )
            let steps = try fixture.store.operationGroupSteps.load(
                groupID: groupID
            )
            XCTAssertEqual(
                steps.filter {
                    $0.stepKey == node.key && $0.status == .started
                }.count,
                2
            )
            XCTAssertEqual(
                steps.filter {
                    $0.stepKey == node.key && $0.status == .succeeded
                }.count,
                1
            )
        }
    }

    func testPersistedRecoveryTimeoutInterruptsBeforeMutationAndRemainsResumable()
        throws
    {
        try withFixture { fixture in
            let dryOptions = fixture.options(command: .up, dryRun: true)
            let liveDriver = fixture.driver(options: dryOptions)
            let preparation = try liveDriver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: preparation
            )
            try persistLifecycleProject(
                fixture: fixture,
                preparation: preparation
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: compiled.plan,
                status: .interrupted,
                completedNodeKeys: []
            )
            let driver = LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            )
            try fixture.wait {
                await fixture.adapter.setMutationDelayNanoseconds(
                    2_000_000_000
                )
            }

            let interrupted = try driver.execute(
                LifecyclePersistedRecoveryRequest(
                    action: .resume,
                    groupID: sourceGroup.id,
                    confirmationPlanSHA256: compiled.plan.planSHA256,
                    stateStoreConfiguration: StateStoreConfiguration(
                        explicitDatabasePath: fixture.databasePath
                    ),
                    timeoutSeconds: 1
                )
            )

            XCTAssertEqual(interrupted.status, .interrupted)
            XCTAssertTrue(interrupted.checkpoint.contains("cancelled"))
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
            XCTAssertEqual(
                try XCTUnwrap(
                    fixture.store.operationGroups.load(id: sourceGroup.id)
                ).status,
                .interrupted
            )

            try fixture.wait {
                await fixture.adapter.setMutationDelayNanoseconds(0)
            }
            let resumed = try driver.execute(
                LifecyclePersistedRecoveryRequest(
                    action: .resume,
                    groupID: sourceGroup.id,
                    confirmationPlanSHA256: compiled.plan.planSHA256,
                    stateStoreConfiguration: StateStoreConfiguration(
                        explicitDatabasePath: fixture.databasePath
                    ),
                    timeoutSeconds: 60
                )
            )

            XCTAssertEqual(resumed.status, .succeeded)
            XCTAssertEqual(
                try fixture.adapterSnapshot().mutations,
                [.create, .start]
            )
        }
    }

    func testPersistedRollbackTimeoutInterruptsBeforeInverseAndRemainsResumable()
        throws
    {
        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(
                fixture: fixture,
                manifestSHA256: String(repeating: "c", count: 64)
            )
            let healthySnapshot = try XCTUnwrap(
                fixture.store.desiredStates.loadRecoverySnapshot(
                    projectID: fixture.projectID
                )
            )
            try seedCompletedUpdate(
                fixture: fixture,
                update: update
            )
            try fixture.store.desiredStates.saveManifestSnapshot(
                projectID: fixture.projectID,
                manifestPath: fixture.manifestPath,
                manifestHash: update.plan.manifestSHA256,
                desiredGeneration: update.plan.providerGeneration,
                manifest: HostwrightManifest(
                    project: "demo",
                    services: [
                        HostwrightService(
                            name: "api",
                            image: update.candidateDesired.image
                        )
                    ]
                ),
                timestamp: "2026-07-23T12:00:01Z",
                mutationProvider: update.plan.providerID.rawValue
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .failed,
                completedNodeKeys: update.completedNodeKeys,
                recoveryStateJSONRedacted:
                    try lifecycleRecoveryStateJSONRedacted(healthySnapshot)
            )
            let request = LifecyclePersistedRecoveryRequest(
                action: .rollback,
                groupID: sourceGroup.id,
                confirmationPlanSHA256: update.plan.planSHA256,
                stateStoreConfiguration: StateStoreConfiguration(
                    explicitDatabasePath: fixture.databasePath
                ),
                timeoutSeconds: 1
            )
            let driver = LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            )
            try fixture.wait {
                await fixture.adapter.setMutationDelayNanoseconds(
                    2_000_000_000
                )
            }

            let interrupted = try driver.execute(request)

            XCTAssertEqual(interrupted.status, .interrupted)
            XCTAssertTrue(interrupted.checkpoint.contains("cancelled"))
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
            XCTAssertEqual(
                try XCTUnwrap(
                    fixture.store.operationGroups.load(id: interrupted.groupID)
                ).status,
                .interrupted
            )

            try fixture.wait {
                await fixture.adapter.setMutationDelayNanoseconds(0)
            }
            let resumed = try driver.execute(
                LifecyclePersistedRecoveryRequest(
                    action: .resume,
                    groupID: interrupted.groupID,
                    confirmationPlanSHA256: interrupted.planSHA256,
                    stateStoreConfiguration: StateStoreConfiguration(
                        explicitDatabasePath: fixture.databasePath
                    ),
                    timeoutSeconds: 60
                )
            )

            XCTAssertEqual(resumed.status, .succeeded)
            XCTAssertEqual(
                try fixture.adapterSnapshot().mutations,
                [.create, .start, .stop, .stop, .remove]
            )
            XCTAssertEqual(
                try fixture.store.desiredStates.loadProject(
                    id: fixture.projectID
                ),
                healthySnapshot.project
            )
            XCTAssertEqual(
                try fixture.store.desiredStates.loadDesiredServices(
                    projectID: fixture.projectID
                ),
                healthySnapshot.desiredServices
            )
        }
    }

    func testPersistedRecoveryRejectsConfirmationGroupAndStatusBeforeMutation() throws {
        try withFixture { fixture in
            let dryOptions = fixture.options(command: .up, dryRun: true)
            let liveDriver = fixture.driver(options: dryOptions)
            let preparation = try liveDriver.prepare(options: dryOptions)
            let compiled = try LifecycleCommandPlanCompiler().compile(
                options: dryOptions,
                preparation: preparation
            )
            try persistLifecycleProject(
                fixture: fixture,
                preparation: preparation
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: compiled.plan,
                status: .failed,
                completedNodeKeys: []
            )
            let driver = LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            )
            let configuration = StateStoreConfiguration(
                explicitDatabasePath: fixture.databasePath
            )

            XCTAssertThrowsError(
                try driver.execute(
                    LifecyclePersistedRecoveryRequest(
                        action: .resume,
                        groupID: sourceGroup.id,
                        confirmationPlanSHA256:
                            String(repeating: "f", count: 64),
                        stateStoreConfiguration: configuration,
                        timeoutSeconds: 60
                    )
                )
            ) {
                XCTAssertEqual(
                    $0 as? LifecyclePersistedRecoveryError,
                    .confirmationMismatch
                )
            }
            XCTAssertThrowsError(
                try driver.execute(
                    LifecyclePersistedRecoveryRequest(
                        action: .resume,
                        groupID: HostwrightResourceUUID.generate(),
                        confirmationPlanSHA256: compiled.plan.planSHA256,
                        stateStoreConfiguration: configuration,
                        timeoutSeconds: 60
                    )
                )
            )
            XCTAssertThrowsError(
                try driver.execute(
                    LifecyclePersistedRecoveryRequest(
                        action: .resume,
                        groupID: sourceGroup.id,
                        confirmationPlanSHA256: compiled.plan.planSHA256,
                        stateStoreConfiguration: configuration,
                        timeoutSeconds: 60
                    )
                )
            )
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
        }
    }

    func testPersistedRollbackRunsExactReverseOrderThroughSharedSaga() throws {
        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(fixture: fixture)
            try seedCompletedUpdate(
                fixture: fixture,
                update: update
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .failed,
                completedNodeKeys: update.completedNodeKeys
            )

            let result = try LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            ).execute(
                LifecyclePersistedRecoveryRequest(
                    action: .rollback,
                    groupID: sourceGroup.id,
                    confirmationPlanSHA256: update.plan.planSHA256,
                    stateStoreConfiguration: StateStoreConfiguration(
                        explicitDatabasePath: fixture.databasePath
                    ),
                    timeoutSeconds: 60
                )
            )
            XCTAssertEqual(
                result.status,
                .succeeded,
                result.recoveryHintRedacted
            )
            let snapshot = try fixture.adapterSnapshot()
            XCTAssertEqual(
                snapshot.mutations,
                [.create, .start, .stop, .stop, .remove]
            )
            XCTAssertEqual(
                snapshot.mutationResourceUUIDs,
                [
                    update.oldResourceUUID,
                    update.oldResourceUUID,
                    update.candidateResourceUUID,
                    update.candidateResourceUUID,
                    update.candidateResourceUUID
                ]
            )
            let sentinelResourceUUID = HostwrightResourceUUID.legacy(
                kind: "service",
                identifier: "sentinel/keep"
            )
            XCTAssertEqual(
                Set(snapshot.resourceUUIDs),
                Set([update.oldResourceUUID, sentinelResourceUUID])
            )
            XCTAssertFalse(
                snapshot.resourceUUIDs.contains(update.candidateResourceUUID)
            )
        }
    }

    func testPersistedRollbackSafeHoldsWhenRestoredRevisionIsNotRunning()
        throws
    {
        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(fixture: fixture)
            try seedCompletedUpdate(fixture: fixture, update: update)
            let completedWithoutPriorStop = Set(
                update.plan.nodes.filter {
                    update.completedNodeKeys.contains($0.key) &&
                        $0.action != .stop
                }.map(\.key)
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .failed,
                completedNodeKeys: completedWithoutPriorStop
            )

            let result = try LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            ).execute(
                LifecyclePersistedRecoveryRequest(
                    action: .rollback,
                    groupID: sourceGroup.id,
                    confirmationPlanSHA256: update.plan.planSHA256,
                    stateStoreConfiguration: StateStoreConfiguration(
                        explicitDatabasePath: fixture.databasePath
                    ),
                    timeoutSeconds: 60
                )
            )

            XCTAssertEqual(result.status, .safeHold)
            XCTAssertEqual(
                result.recoveryReasonCode,
                LifecycleRecoverySafeHoldReason.restoredHealthFailed.rawValue
            )
            XCTAssertTrue(result.checkpoint.contains("restored-health-safe-hold"))
            let snapshot = try fixture.adapterSnapshot()
            XCTAssertEqual(snapshot.mutations, [.create, .stop, .stop, .remove])
            XCTAssertTrue(snapshot.resourceUUIDs.contains(update.oldResourceUUID))
            XCTAssertFalse(
                snapshot.resourceUUIDs.contains(update.candidateResourceUUID)
            )
            let group = try XCTUnwrap(
                fixture.store.operationGroups.load(id: result.groupID)
            )
            XCTAssertEqual(group.status, .failed)
            XCTAssertTrue(
                group.metadataJSONRedacted.contains(
                    LifecycleRecoverySafeHoldReason.restoredHealthFailed.rawValue
                )
            )
        }
    }

    func testPersistedRollbackReobservesInterruptedEffectPendingAndCleansExactResource()
        throws
    {
        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(fixture: fixture)
            let create = try XCTUnwrap(
                update.plan.nodes.first {
                    $0.action == .create &&
                        $0.resourceUUID == update.candidateResourceUUID
                }
            )
            let start = try XCTUnwrap(
                update.plan.nodes.first {
                    $0.action == .start &&
                        $0.resourceUUID == update.candidateResourceUUID
                }
            )
            try seedRecoveryCandidate(
                fixture: fixture,
                update: update,
                lifecycle: .running
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .interrupted,
                completedNodeKeys: [create.key],
                terminalCheckpoint: "\(start.key):effect-pending"
            )
            try appendStartedRecoveryStep(
                store: fixture.store,
                group: sourceGroup,
                node: start
            )

            let result = try LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            ).execute(
                LifecyclePersistedRecoveryRequest(
                    action: .rollback,
                    groupID: sourceGroup.id,
                    confirmationPlanSHA256: update.plan.planSHA256,
                    stateStoreConfiguration: StateStoreConfiguration(
                        explicitDatabasePath: fixture.databasePath
                    ),
                    timeoutSeconds: 60
                )
            )

            XCTAssertEqual(result.status, .succeeded)
            let snapshot = try fixture.adapterSnapshot()
            XCTAssertEqual(snapshot.mutations, [.stop, .remove])
            XCTAssertEqual(
                snapshot.mutationResourceUUIDs,
                [update.candidateResourceUUID, update.candidateResourceUUID]
            )
            XCTAssertFalse(
                snapshot.resourceUUIDs.contains(update.candidateResourceUUID)
            )
            XCTAssertTrue(snapshot.resourceUUIDs.contains(update.oldResourceUUID))
            XCTAssertFalse(
                try fixture.store.ownership.loadAll().contains {
                    $0.resourceUUID == update.candidateResourceUUID
                }
            )
        }
    }

    func testPersistedRollbackExcludesReobservedInterruptedNoEffect() throws {
        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(fixture: fixture)
            let create = try XCTUnwrap(
                update.plan.nodes.first {
                    $0.action == .create &&
                        $0.resourceUUID == update.candidateResourceUUID
                }
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .interrupted,
                completedNodeKeys: [],
                terminalCheckpoint: "\(create.key):effect-pending"
            )
            try appendStartedRecoveryStep(
                store: fixture.store,
                group: sourceGroup,
                node: create
            )

            let result = try LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            ).execute(
                LifecyclePersistedRecoveryRequest(
                    action: .rollback,
                    groupID: sourceGroup.id,
                    confirmationPlanSHA256: update.plan.planSHA256,
                    stateStoreConfiguration: StateStoreConfiguration(
                        explicitDatabasePath: fixture.databasePath
                    ),
                    timeoutSeconds: 60
                )
            )

            XCTAssertEqual(result.status, .succeeded)
            XCTAssertTrue(result.completedNodeKeys.isEmpty)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
        }
    }

    func testCompletedCompensationRecoveryRestoresExactObservedResourceFence()
        throws
    {
        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(
                fixture: fixture,
                manifestSHA256: String(repeating: "c", count: 64)
            )
            let healthySnapshot = try XCTUnwrap(
                fixture.store.desiredStates.loadRecoverySnapshot(
                    projectID: fixture.projectID
                )
            )
            try fixture.store.desiredStates.saveManifestSnapshot(
                projectID: fixture.projectID,
                manifestPath: fixture.manifestPath,
                manifestHash: update.plan.manifestSHA256,
                desiredGeneration: update.plan.providerGeneration,
                manifest: HostwrightManifest(
                    project: "demo",
                    services: [
                        HostwrightService(
                            name: "api",
                            image: update.candidateDesired.image
                        )
                    ]
                ),
                timestamp: "2026-07-23T12:00:01Z",
                mutationProvider: update.plan.providerID.rawValue
            )
            XCTAssertNotEqual(
                try fixture.store.desiredStates.loadDesiredServices(
                    projectID: fixture.projectID
                ),
                healthySnapshot.desiredServices
            )
            let oldRecord = try XCTUnwrap(
                fixture.store.ownership.loadAll().first {
                    $0.resourceUUID == update.oldResourceUUID
                }
            )
            let operationFence = try XCTUnwrap(
                update.plan.nodes.first?.fencingToken
            )
            XCTAssertNotEqual(oldRecord.fencingToken, operationFence)
            XCTAssertNotNil(
                try fixture.store.ownership.advanceFencingToken(
                    resourceIdentifier: oldRecord.resourceIdentifier,
                    runtimeAdapter: oldRecord.runtimeAdapter,
                    expectedResourceUUID: oldRecord.resourceUUID,
                    expectedFencingToken: oldRecord.fencingToken,
                    newFencingToken: operationFence,
                    observedAt: "2026-07-23T12:00:01Z"
                )
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .failed,
                completedNodeKeys: [],
                terminalCheckpoint: "compensated",
                terminalMetadataJSONRedacted:
                    #"{"result":"compensated"}"#,
                recoveryStateJSONRedacted:
                    try lifecycleRecoveryStateJSONRedacted(healthySnapshot)
            )
            XCTAssertEqual(
                try fixture.store.desiredStates.loadProject(
                    id: fixture.projectID
                ).manifestHash,
                update.plan.manifestSHA256
            )
            try fixture.wait {
                await fixture.adapter.setStrictOwnedHintFences(true)
            }
            let request = LifecyclePersistedRecoveryRequest(
                action: .rollback,
                groupID: sourceGroup.id,
                confirmationPlanSHA256: update.plan.planSHA256,
                stateStoreConfiguration: StateStoreConfiguration(
                    explicitDatabasePath: fixture.databasePath
                ),
                timeoutSeconds: 60
            )
            let driver = LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            )

            let result = try driver.execute(request)

            XCTAssertEqual(result.status, .alreadySucceeded)
            XCTAssertEqual(
                result.checkpoint,
                "compensated-projection-verified"
            )
            let restored = try XCTUnwrap(
                fixture.store.ownership.loadAll().first {
                    $0.resourceUUID == update.oldResourceUUID
                }
            )
            XCTAssertEqual(restored.fencingToken, oldRecord.fencingToken)
            XCTAssertEqual(
                try fixture.store.desiredStates.loadProject(
                    id: fixture.projectID
                ),
                healthySnapshot.project
            )
            XCTAssertEqual(
                try fixture.store.desiredStates.loadDesiredServices(
                    projectID: fixture.projectID
                ),
                healthySnapshot.desiredServices
            )
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])

            let repeated = try driver.execute(request)
            XCTAssertEqual(repeated.status, .alreadySucceeded)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
        }
    }

    func testPersistedRollbackSafeHoldPreservesRecoveryDetailsInTextAndJSON()
        throws
    {
        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(
                fixture: fixture,
                preStopHook: ["/bin/drain"]
            )
            let hook = try XCTUnwrap(
                update.plan.nodes.first { $0.action == .runHook }
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .failed,
                completedNodeKeys: [hook.key]
            )
            let baseArguments = [
                "recovery", "rollback",
                "--group", sourceGroup.id,
                "--confirm-plan", update.plan.planSHA256,
                "--state-db", fixture.databasePath
            ]
            let expectedCommands = [
                "hostwright inspect --output json",
                "hostwright recovery --output json",
                "hostwright update --dry-run"
            ]

            let text = HostwrightCLI.run(
                arguments: baseArguments,
                environment: fixture.environment
            )
            XCTAssertEqual(
                text.exitCode,
                CLIExitCode.partialFailure.rawValue,
                text.standardError
            )
            XCTAssertTrue(
                text.standardError.contains("Affected nodes: \(hook.key)")
            )
            XCTAssertTrue(
                text.standardError.contains(
                    "Operator commands:\n" +
                        expectedCommands.map { "- \($0)" }.joined(separator: "\n")
                )
            )

            let json = HostwrightCLI.run(
                arguments: baseArguments + ["--output", "json"],
                environment: fixture.environment
            )
            XCTAssertEqual(
                json.exitCode,
                CLIExitCode.partialFailure.rawValue,
                json.standardError
            )
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(
                    with: Data(json.standardError.utf8)
                ) as? [String: Any]
            )
            let expectedMessage = RuntimeRedactionPolicy.default.redact(
                "Hook \(hook.key) completed and its external effects cannot be inverted safely."
            ) + " Recovery remains in safe hold."
            XCTAssertEqual(
                object["message"] as? String,
                expectedMessage
            )
            XCTAssertEqual(
                object["affectedNodeKeys"] as? [String],
                [hook.key]
            )
            XCTAssertEqual(
                object["operatorCommands"] as? [String],
                expectedCommands
            )
        }
    }

    func testPersistedRollbackResumesWithoutDuplicateInverseAfterCancellation() throws {
        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(fixture: fixture)
            try seedCompletedUpdate(
                fixture: fixture,
                update: update
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .failed,
                completedNodeKeys: update.completedNodeKeys
            )
            try fixture.wait {
                await fixture.adapter.cancelBeforeMutation(at: 1)
            }
            let request = LifecyclePersistedRecoveryRequest(
                action: .rollback,
                groupID: sourceGroup.id,
                confirmationPlanSHA256: update.plan.planSHA256,
                stateStoreConfiguration: StateStoreConfiguration(
                    explicitDatabasePath: fixture.databasePath
                ),
                timeoutSeconds: 60
            )
            let driver = LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            )

            let interrupted = try driver.execute(request)
            XCTAssertEqual(interrupted.status, .interrupted)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [.create])

            let resumed = try driver.execute(request)
            XCTAssertEqual(resumed.status, .succeeded)
            let snapshot = try fixture.adapterSnapshot()
            XCTAssertEqual(
                snapshot.mutations,
                [.create, .start, .stop, .stop, .remove]
            )
            XCTAssertEqual(
                snapshot.mutationResourceUUIDs.filter {
                    $0 == update.oldResourceUUID
                }.count,
                2
            )
            let sentinelResourceUUID = HostwrightResourceUUID.legacy(
                kind: "service",
                identifier: "sentinel/keep"
            )
            XCTAssertEqual(
                Set(snapshot.resourceUUIDs),
                Set([update.oldResourceUUID, sentinelResourceUUID])
            )
            XCTAssertFalse(
                snapshot.resourceUUIDs.contains(update.candidateResourceUUID)
            )
        }
    }

    func testPersistedRollbackSafeHoldsForIrreversibleHookAndMissingOwnership() throws {
        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(
                fixture: fixture,
                preStopHook: ["/bin/drain"]
            )
            let hook = try XCTUnwrap(
                update.plan.nodes.first { $0.action == .runHook }
            )
            let hookGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .failed,
                completedNodeKeys: [hook.key]
            )
            let driver = LifecyclePersistedRecoveryDriver(
                environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
            )
            let configuration = StateStoreConfiguration(
                explicitDatabasePath: fixture.databasePath
            )

            XCTAssertThrowsError(
                try driver.execute(
                    LifecyclePersistedRecoveryRequest(
                        action: .rollback,
                        groupID: hookGroup.id,
                        confirmationPlanSHA256: update.plan.planSHA256,
                        stateStoreConfiguration: configuration,
                        timeoutSeconds: 60
                    )
                )
            ) {
                guard case .safeHold =
                    $0 as? LifecyclePersistedRecoveryError else {
                    return XCTFail("Expected irreversible-hook safe hold, got \($0)")
                }
            }
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
        }

        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(fixture: fixture)
            let create = try XCTUnwrap(
                update.plan.nodes.first {
                    $0.action == .create &&
                        $0.resourceUUID == update.candidateResourceUUID
                }
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .failed,
                completedNodeKeys: [create.key]
            )

            XCTAssertThrowsError(
                try LifecyclePersistedRecoveryDriver(
                    environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
                ).execute(
                    LifecyclePersistedRecoveryRequest(
                        action: .rollback,
                        groupID: sourceGroup.id,
                        confirmationPlanSHA256: update.plan.planSHA256,
                        stateStoreConfiguration: StateStoreConfiguration(
                            explicitDatabasePath: fixture.databasePath
                        ),
                        timeoutSeconds: 60
                    )
                )
            ) {
                guard case .safeHold =
                    $0 as? LifecyclePersistedRecoveryError else {
                    return XCTFail("Expected missing-ownership safe hold, got \($0)")
                }
            }
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
        }
    }

    func testPersistedRollbackDoesNotUseCrossProjectOwnershipAsProof() throws {
        try withFixture(existingManagedResource: true) { fixture in
            let update = try recoveryUpdateFixture(fixture: fixture)
            let create = try XCTUnwrap(
                update.plan.nodes.first {
                    $0.action == .create &&
                        $0.resourceUUID == update.candidateResourceUUID
                }
            )
            try fixture.store.desiredStates.saveManifestSnapshot(
                projectID: "project-foreign",
                manifestPath: nil,
                manifestHash: String(repeating: "f", count: 64),
                desiredGeneration: 1,
                manifest: HostwrightManifest(
                    project: "foreign",
                    services: [
                        HostwrightService(
                            name: "api",
                            image: update.candidateDesired.image
                        )
                    ]
                ),
                timestamp: "2026-07-23T12:00:00Z",
                mutationProvider: RuntimeProviderID.appleContainerCLI.rawValue
            )
            let foreignProject = try fixture.store.desiredStates.loadProject(
                id: "project-foreign"
            )
            try fixture.store.ownership.upsert(
                OwnershipRecord(
                    id: "ownership-foreign-candidate",
                    resourceIdentifier: update.candidateResourceIdentifier,
                    resourceType: "container",
                    projectID: foreignProject.id,
                    serviceName: "api",
                    runtimeAdapter: RuntimeProviderID.appleContainerCLI.rawValue,
                    createdAt: "2026-07-23T12:00:00Z",
                    observedAt: "2026-07-23T12:00:00Z",
                    cleanupEligible: true,
                    metadataJSONRedacted: "{}",
                    identityVersion: RuntimeManagedResourceIdentity.currentVersion,
                    resourceUUID: update.candidateResourceUUID,
                    resourceGeneration: create.resourceGeneration,
                    projectResourceUUID: foreignProject.resourceUUID,
                    projectGeneration: foreignProject.providerGeneration,
                    providerGeneration: update.plan.providerGeneration,
                    fencingToken: create.fencingToken
                )
            )
            let sourceGroup = try persistLifecycleGroup(
                store: fixture.store,
                plan: update.plan,
                status: .failed,
                completedNodeKeys: [create.key]
            )

            XCTAssertThrowsError(
                try LifecyclePersistedRecoveryDriver(
                    environment: fixture.environment,
                schedulerActivationValidator: fixture.recoveryActivationValidator
                ).execute(
                    LifecyclePersistedRecoveryRequest(
                        action: .rollback,
                        groupID: sourceGroup.id,
                        confirmationPlanSHA256: update.plan.planSHA256,
                        stateStoreConfiguration: StateStoreConfiguration(
                            explicitDatabasePath: fixture.databasePath
                        ),
                        timeoutSeconds: 60
                    )
                )
            ) {
                guard case .safeHold =
                    $0 as? LifecyclePersistedRecoveryError else {
                    return XCTFail("Expected cross-project ownership safe hold, got \($0)")
                }
            }
            XCTAssertEqual(try fixture.store.operationGroups.loadAll().count, 1)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [])
        }
    }
}

private struct LifecycleRecoveryUpdateFixture {
    let plan: LifecyclePlan
    let oldDesired: DesiredRuntimeService
    let candidateDesired: DesiredRuntimeService
    let oldResourceIdentifier: String
    let oldResourceUUID: String
    let candidateResourceIdentifier: String
    let candidateResourceUUID: String
    let completedNodeKeys: Set<String>
}

private func recoveryUpdateFixture(
    fixture: LifecycleLiveDriverFixture,
    preStopHook: [String]? = nil,
    manifestSHA256: String = String(repeating: "a", count: 64)
) throws -> LifecycleRecoveryUpdateFixture {
    let oldRecord = try XCTUnwrap(
        fixture.store.ownership.loadAll().first {
            $0.projectID == fixture.projectID &&
                $0.serviceName == "api"
        }
    )
    let identity = RuntimeServiceIdentity(
        projectName: "demo",
        serviceName: "api"
    )
    let policy = RuntimeUpdatePolicy(
        strategy: .rolling,
        maxSurge: 1,
        maxUnavailable: 0,
        progressDeadlineSeconds: 120
    )
    let oldDesired = DesiredRuntimeService(
        identity: identity,
        image:
            "registry.example/api@sha256:\(String(repeating: "a", count: 64))",
        updatePolicy: policy,
        hooks: RuntimeLifecycleHooks(preStop: preStopHook),
        virtualization: false
    )
    let candidateDesired = DesiredRuntimeService(
        identity: identity,
        image:
            "registry.example/api@sha256:\(String(repeating: "b", count: 64))",
        updatePolicy: policy,
        virtualization: false
    )
    let candidateIdentity = RuntimeServiceIdentity(
        projectName: "demo",
        serviceName: "api",
        instanceName: "candidate-g2"
    )
    let candidateIdentifier = candidateIdentity.managedResourceIdentifier
    let candidateUUID = HostwrightResourceUUID.legacy(
        kind: "service-revision",
        identifier: "\(oldRecord.resourceUUID):2:candidate"
    )
    let project = try fixture.store.desiredStates.loadProject(
        id: fixture.projectID
    )
    let capability = lifecycleLiveCapability(build: "25F90")
    let observationSHA256 = String(repeating: "b", count: 64)
    let planFence = lifecyclePlanFence(
        command: .update,
        manifestSHA256: manifestSHA256,
        observationSHA256: observationSHA256,
        capabilitySHA256: capability.canonicalSHA256,
        projectID: fixture.projectID,
        providerID: .appleContainerCLI,
        providerGeneration: 1,
        selectedServices: ["api"],
        timeoutSeconds: policy.progressDeadlineSeconds,
        parallelism: 1,
        resourceBindings: [
            try LifecycleResourceBinding(
                record: oldRecord,
                identity: identity,
                providerID: .appleContainerCLI
            )
        ]
    )
    let update = try LifecycleUpdatePlanner().plan(
        previous: DesiredRuntimeState(
            projectName: "demo",
            services: [oldDesired]
        ),
        desired: DesiredRuntimeState(
            projectName: "demo",
            services: [candidateDesired]
        ),
        resources: [
            identity: LifecycleUpdateResourceIdentity(
                identity: identity,
                currentResourceIdentifier: oldRecord.resourceIdentifier,
                currentResourceUUID: oldRecord.resourceUUID,
                currentGeneration: oldRecord.resourceGeneration,
                candidateResourceIdentifier: candidateIdentifier,
                candidateResourceUUID: candidateUUID,
                candidateGeneration: oldRecord.resourceGeneration + 1
            )
        ],
        fencingToken: planFence
    )
    let plan = try LifecyclePlan(
        command: .update,
        projectID: fixture.projectID,
        projectName: "demo",
        projectResourceUUID: project.resourceUUID,
        projectGeneration: 1,
        providerID: .appleContainerCLI,
        providerGeneration: 1,
        manifestSHA256: manifestSHA256,
        observationSHA256: observationSHA256,
        capabilitySHA256: capability.canonicalSHA256,
        parallelism: 1,
        nodes: update.nodes
    )
    let completedActions: Set<LifecyclePlanAction> = [
        .create,
        .start,
        .stop,
        .promote,
        .retire
    ]
    return LifecycleRecoveryUpdateFixture(
        plan: plan,
        oldDesired: oldDesired,
        candidateDesired: candidateDesired,
        oldResourceIdentifier: oldRecord.resourceIdentifier,
        oldResourceUUID: oldRecord.resourceUUID,
        candidateResourceIdentifier: candidateIdentifier,
        candidateResourceUUID: candidateUUID,
        completedNodeKeys: Set(
            plan.nodes.filter {
                completedActions.contains($0.action)
            }.map(\.key)
        )
    )
}

private func seedCompletedUpdate(
    fixture: LifecycleLiveDriverFixture,
    update: LifecycleRecoveryUpdateFixture
) throws {
    let oldRecord = try XCTUnwrap(
        fixture.store.ownership.loadAll().first {
            $0.resourceUUID == update.oldResourceUUID
        }
    )
    try finalizeRetiredOwnershipFixture(
        store: fixture.store,
        ownership: oldRecord
    )
    let candidateRecord = OwnershipRecord(
        id: "ownership-candidate",
        resourceIdentifier: update.candidateResourceIdentifier,
        resourceType: "container",
        projectID: fixture.projectID,
        serviceName: "api",
        runtimeAdapter: RuntimeProviderID.appleContainerCLI.rawValue,
        createdAt: "2026-07-23T12:00:00Z",
        observedAt: "2026-07-23T12:00:00Z",
        cleanupEligible: true,
        metadataJSONRedacted: "{}",
        identityVersion: RuntimeManagedResourceIdentity.currentVersion,
        resourceUUID: update.candidateResourceUUID,
        resourceGeneration: 2,
        projectResourceUUID: oldRecord.projectResourceUUID,
        projectGeneration: oldRecord.projectGeneration,
        providerGeneration: oldRecord.providerGeneration,
        fencingToken: update.plan.nodes[0].fencingToken
    )
    try fixture.store.ownership.upsert(candidateRecord)
    let candidateProjectUUID = try XCTUnwrap(
        candidateRecord.projectResourceUUID
    )
    let candidateOwnership = RuntimeInventoryOwnershipEvidence(
        resourceUUID: candidateRecord.resourceUUID,
        projectUUID: candidateProjectUUID,
        resourceGeneration: candidateRecord.resourceGeneration,
        projectGeneration: candidateRecord.projectGeneration,
        providerID: .appleContainerCLI,
        providerGeneration: candidateRecord.providerGeneration,
        fencingToken: candidateRecord.fencingToken
    )
    try fixture.wait {
        await fixture.adapter.seedUpdateState(
            retiredResourceUUID: update.oldResourceUUID,
            candidate: update.candidateDesired,
            candidateResourceIdentifier: update.candidateResourceIdentifier,
            candidateOwnership: candidateOwnership
        )
    }
}

private func finalizeRetiredOwnershipFixture(
    store: SQLiteStateStore,
    ownership: OwnershipRecord
) throws {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let expiry = ISO8601DateFormatter().string(
        from: Date().addingTimeInterval(300)
    )
    let fence = HostwrightResourceUUID.generate()
    let advanced = try XCTUnwrap(
        store.ownership.advanceFencingToken(
            resourceIdentifier: ownership.resourceIdentifier,
            runtimeAdapter: ownership.runtimeAdapter,
            expectedResourceUUID: ownership.resourceUUID,
            expectedFencingToken: ownership.fencingToken,
            newFencingToken: fence,
            observedAt: timestamp
        )
    )
    let groupID = HostwrightResourceUUID.generate()
    let operationID = HostwrightResourceUUID.generate()
    let owner = "hostwright-test-finalizer:\(operationID)"
    let planHash = String(repeating: "d", count: 64)
    let group = try XCTUnwrap(
        store.operationGroups.acquire(
            OperationGroupRecord(
                id: groupID,
                operationID: operationID,
                groupKind: "cleanup-v1",
                projectID: advanced.projectID,
                serviceName: advanced.serviceName,
                plannedActionType: "deleteManagedContainer",
                status: .active,
                groupIdempotencyKey: planHash,
                planHash: planHash,
                checkpoint: "ownership-deletion-intent-persisted",
                lockOwner: owner,
                lockExpiresAt: expiry,
                rollbackAvailable: false,
                manualRecoveryHintRedacted: "",
                createdAt: timestamp,
                updatedAt: timestamp,
                metadataJSONRedacted: "{}",
                fencingToken: fence,
                intentJSONRedacted: "{}",
                compensationJSONRedacted: "[]",
                verificationJSONRedacted: "{}"
            ),
            currentTimestamp: timestamp
        ).acquired
    )
    let previous = try OwnershipAuthorityMetadata.decode(
        from: advanced.metadataJSONRedacted
    )
    let deleting = try OwnershipAuthorityRecord.lifecycle(
        ownership: advanced,
        operationGroup: group,
        finalizerState: .releasing,
        deletionTimestamp: timestamp,
        handoffGeneration: (previous?.handoffGeneration ?? 0) + 1
    )
    try store.ownership.upsert(
        OwnershipRecord(
            id: advanced.id,
            resourceIdentifier: advanced.resourceIdentifier,
            resourceType: advanced.resourceType,
            projectID: advanced.projectID,
            serviceName: advanced.serviceName,
            runtimeAdapter: advanced.runtimeAdapter,
            createdAt: advanced.createdAt,
            observedAt: timestamp,
            cleanupEligible: advanced.cleanupEligible,
            metadataJSONRedacted: try OwnershipAuthorityMetadata.encode(
                deleting,
                into: advanced.metadataJSONRedacted
            ),
            identityVersion: advanced.identityVersion,
            resourceUUID: advanced.resourceUUID,
            resourceGeneration: advanced.resourceGeneration,
            projectResourceUUID: advanced.projectResourceUUID,
            projectGeneration: advanced.projectGeneration,
            providerGeneration: advanced.providerGeneration,
            fencingToken: advanced.fencingToken
        )
    )
    _ = try store.ownership.markCleanupCompleted(
        resourceIdentifier: advanced.resourceIdentifier,
        runtimeAdapter: advanced.runtimeAdapter,
        expectedResourceUUID: advanced.resourceUUID,
        expectedFencingToken: advanced.fencingToken,
        expectedOperationGroupID: group.id,
        expectedLeaseOwner: owner,
        expectedLeaseExpiresAt: expiry,
        observedAt: timestamp
    )
    try store.operationGroups.finishExactLease(
        groupID: group.id,
        expectedFencingToken: group.fencingToken,
        expectedLockOwner: owner,
        expectedLockExpiresAt: expiry,
        status: .succeeded,
        checkpoint: "ownership-finalizers-complete",
        manualRecoveryHintRedacted: "",
        updatedAt: timestamp,
        metadataJSONRedacted: "{}"
    )
}

private func seedRecoveryCandidate(
    fixture: LifecycleLiveDriverFixture,
    update: LifecycleRecoveryUpdateFixture,
    lifecycle: RuntimeInventoryLifecycleState
) throws {
    let create = try XCTUnwrap(
        update.plan.nodes.first {
            $0.action == .create &&
                $0.resourceUUID == update.candidateResourceUUID
        }
    )
    let desired = try LifecycleRevisionCodec.decodeRedactedDesiredJSON(
        create.desiredSpecificationJSONRedacted
    )
    let record = OwnershipRecord(
        id: "ownership-interrupted-candidate",
        resourceIdentifier: update.candidateResourceIdentifier,
        resourceType: "container",
        projectID: fixture.projectID,
        serviceName: "api",
        runtimeAdapter: RuntimeProviderID.appleContainerCLI.rawValue,
        createdAt: "2026-07-23T12:00:00Z",
        observedAt: "2026-07-23T12:00:00Z",
        cleanupEligible: true,
        metadataJSONRedacted: "{}",
        identityVersion: RuntimeManagedResourceIdentity.currentVersion,
        resourceUUID: update.candidateResourceUUID,
        resourceGeneration: create.resourceGeneration,
        projectResourceUUID: update.plan.projectResourceUUID,
        projectGeneration: update.plan.projectGeneration,
        providerGeneration: update.plan.providerGeneration,
        fencingToken: create.fencingToken
    )
    try fixture.store.ownership.upsert(record)
    let ownership = RuntimeInventoryOwnershipEvidence(
        resourceUUID: record.resourceUUID,
        projectUUID: update.plan.projectResourceUUID,
        resourceGeneration: record.resourceGeneration,
        projectGeneration: update.plan.projectGeneration,
        providerID: update.plan.providerID,
        providerGeneration: update.plan.providerGeneration,
        fencingToken: create.fencingToken
    )
    try fixture.wait {
        await fixture.adapter.seedRecoveryResource(
            desired: desired,
            resourceIdentifier: update.candidateResourceIdentifier,
            lifecycle: lifecycle,
            ownership: ownership
        )
    }
}

private func appendStartedRecoveryStep(
    store: SQLiteStateStore,
    group: OperationGroupRecord,
    node: LifecyclePlanNode
) throws {
    let timestamp = "2026-07-23T12:00:01Z"
    try store.operationGroupSteps.append(
        OperationGroupStepRecord(
            id: HostwrightResourceUUID.generate(),
            groupID: group.id,
            stepKey: node.key,
            direction: .forward,
            plannedActionType: node.action.rawValue,
            serviceName: node.serviceName,
            resourceIdentifier: node.resourceIdentifier,
            stepIdempotencyKey: "\(node.idempotencyKey):forward:1",
            status: .started,
            startedAt: timestamp,
            updatedAt: timestamp,
            finishedAt: nil,
            lastErrorRedacted: nil,
            manualRecoveryHintRedacted:
                "Re-observe the exact owned effect before recovery.",
            metadataJSONRedacted:
                #"{"attempt":1,"checkpoint":"effect-pending"}"#
        )
    )
}

private func persistLifecycleProject(
    fixture: LifecycleLiveDriverFixture,
    preparation: LifecycleCommandPreparation
) throws {
    let manifest = try ManifestValidator.validated(
        fixture.manifestSource.value
    )
    try fixture.store.desiredStates.saveManifestSnapshot(
        projectID: preparation.projectID,
        manifestPath: fixture.manifestPath,
        manifestHash: preparation.manifestSHA256,
        desiredGeneration: preparation.providerGeneration,
        manifest: manifest,
        timestamp: "2026-07-23T12:00:00Z",
        mutationProvider: preparation.providerID.rawValue
    )
}

@discardableResult
private func persistLifecycleGroup(
    store: SQLiteStateStore,
    plan: LifecyclePlan,
    status: OperationGroupStatus,
    completedNodeKeys: Set<String>,
    terminalCheckpoint: String? = nil,
    terminalMetadataJSONRedacted: String = "{}",
    recoveryStateJSONRedacted: String? = nil,
    groupIdempotencyKey: String? = nil,
    fencingToken: String? = nil
) throws -> OperationGroupRecord {
    let groupID = HostwrightResourceUUID.legacy(
        kind: "recovery-source-group",
        identifier: "\(plan.planSHA256):\(status.rawValue):\(completedNodeKeys.sorted())"
    )
    let operationID = HostwrightResourceUUID.legacy(
        kind: "recovery-source-operation",
        identifier: groupID
    )
    let timestamp = "2026-07-23T12:00:00Z"
    try appendSupplyChainNotRequiredMarkers(
        store: store,
        plan: plan,
        timestamp: timestamp
    )
    let record = OperationGroupRecord(
        id: groupID,
        operationID: operationID,
        groupKind: "lifecycle-v1",
        projectID: plan.projectID,
        serviceName: nil,
        plannedActionType: plan.command.rawValue,
        status: .active,
        groupIdempotencyKey: groupIdempotencyKey ?? plan.planSHA256,
        planHash: plan.planSHA256,
        checkpoint: "intent-persisted",
        lockOwner: "recovery-test",
        lockExpiresAt: nil,
        rollbackAvailable: plan.nodes.contains {
            $0.compensation != nil
        },
        manualRecoveryHintRedacted: "",
        createdAt: timestamp,
        updatedAt: timestamp,
        metadataJSONRedacted: "{}",
        fencingToken: fencingToken ?? plan.nodes.first?.fencingToken,
        intentJSONRedacted: try LifecyclePersistedIntentCodec.encode(
            plan,
            recoveryStateJSONRedacted:
                recoveryStateJSONRedacted
        ),
        compensationJSONRedacted: "[]",
        verificationJSONRedacted: "{}"
    )
    let acquired = try store.operationGroups.acquire(record)
    _ = try XCTUnwrap(acquired.acquired)
    for node in plan.nodes where completedNodeKeys.contains(node.key) {
        try store.operationGroupSteps.append(
            OperationGroupStepRecord(
                id: HostwrightResourceUUID.generate(),
                groupID: groupID,
                stepKey: node.key,
                direction: .forward,
                plannedActionType: node.action.rawValue,
                serviceName: node.serviceName,
                resourceIdentifier: node.resourceIdentifier,
                stepIdempotencyKey:
                    "\(node.idempotencyKey):forward:1",
                status: .succeeded,
                startedAt: timestamp,
                updatedAt: timestamp,
                finishedAt: timestamp,
                lastErrorRedacted: nil,
                manualRecoveryHintRedacted: "",
                metadataJSONRedacted:
                    #"{"attempt":1,"planNodeIdempotencyKey":"\#(node.idempotencyKey)"}"#
            ),
            expectedFencingToken: record.fencingToken
        )
    }
    try store.operationGroups.finish(
        groupID: groupID,
        status: status,
        checkpoint: terminalCheckpoint ?? {
            let nodeKey = plan.nodes.first?.key ?? "lifecycle"
            return status == .interrupted
                ? "\(nodeKey):cancelled-before-effect"
                : "\(nodeKey):ambiguous-effect"
        }(),
        manualRecoveryHintRedacted: "test recovery",
        updatedAt: timestamp,
        metadataJSONRedacted: terminalMetadataJSONRedacted
    )
    return try XCTUnwrap(store.operationGroups.load(id: groupID))
}

private func appendSupplyChainNotRequiredMarkers(
    store: SQLiteStateStore,
    plan: LifecyclePlan,
    timestamp: String = "2026-07-23T12:00:00Z"
) throws {
    let vulnerabilityPayload = try JSONSerialization.data(
        withJSONObject: [
            "planSHA256": plan.planSHA256,
            "projectID": plan.projectID,
            "required": false
        ],
        options: [.sortedKeys, .withoutEscapingSlashes]
    )
    let provenancePayload = try JSONSerialization.data(
        withJSONObject: [
            "planSHA256": plan.planSHA256,
            "projectID": plan.projectID,
            "required": false,
            "policySHA256": NSNull()
        ],
        options: [.sortedKeys, .withoutEscapingSlashes]
    )
    try store.events.append([
        EventRecord(
            id: UUID().uuidString.lowercased(),
            timestamp: timestamp,
            severity: .info,
            type: "image.vulnerability.lifecycle.not-required",
            source: "hostwright.lifecycle",
            projectID: nil,
            serviceName: nil,
            runtimeAdapter: plan.providerID.rawValue,
            message:
                "Image vulnerability policy was not required for this exact lifecycle plan.",
            payloadJSONRedacted: String(
                decoding: vulnerabilityPayload,
                as: UTF8.self
            )
        ),
        EventRecord(
            id: UUID().uuidString.lowercased(),
            timestamp: timestamp,
            severity: .info,
            type: "image.provenance.lifecycle.not-required",
            source: "hostwright.lifecycle",
            projectID: nil,
            serviceName: nil,
            runtimeAdapter: plan.providerID.rawValue,
            message:
                "Image provenance policy was not required for this exact lifecycle plan.",
            payloadJSONRedacted: String(
                decoding: provenancePayload,
                as: UTF8.self
            )
        )
    ])
}

struct LifecycleLiveAdapterSnapshot: Equatable, Sendable {
    let mutations: [PlannedRuntimeActionKind]
    let completionRequirements: [Bool]
    let mutationResourceUUIDs: [String]
    let intentWasPresentBeforeEveryMutation: Bool
    let createdSecretValues: [String]
    let resourceUUIDs: [String]
    let networkCreateAttempts: [LifecycleLiveNetworkCreateAttempt]
    let observationDesiredStates: [DesiredRuntimeState]
}

struct LifecycleLiveNetworkCreateAttempt: Equatable, Sendable {
    let context: RuntimeMutationContext
    let project: StateProjectRecord
}

struct LifecycleLiveTestResource: Sendable {
    let desired: DesiredRuntimeService
    let resourceIdentifier: String
    let runtimeID: String
    var lifecycle: RuntimeInventoryLifecycleState
    var ownership: RuntimeInventoryOwnershipEvidence?

    init(
        desired: DesiredRuntimeService,
        resourceIdentifier: String? = nil,
        runtimeID: String,
        lifecycle: RuntimeInventoryLifecycleState,
        ownership: RuntimeInventoryOwnershipEvidence?
    ) {
        self.desired = desired
        self.resourceIdentifier =
            resourceIdentifier ?? desired.identity.managedResourceIdentifier
        self.runtimeID = runtimeID
        self.lifecycle = lifecycle
        self.ownership = ownership
    }
}

actor LifecycleLiveTestAdapter:
    RuntimeImageLifecycleProviding,
    RuntimeNetworkProvider
{
    private var providerSnapshot: RuntimeCapabilitySnapshot
    private var resources: [LifecycleLiveTestResource]
    private let imageEvidence: RuntimeLocalImageEvidence
    private let stateDatabasePath: String
    private let projectID: String
    private var mutations: [PlannedRuntimeActionKind] = []
    private var completionRequirements: [Bool] = []
    private var mutationResourceUUIDs: [String] = []
    private var intentChecks: [Bool] = []
    private var createdSecretValues: [String] = []
    private var networkCreateAttempts: [LifecycleLiveNetworkCreateAttempt] = []
    private var observationDesiredStates: [DesiredRuntimeState] = []
    private var deletionFailure = false
    private var creationFailure = false
    private var cancellationMutationIndex: Int?
    private var mutationDelayNanoseconds: UInt64 = 0
    private var inventoryObserver: (@Sendable () throws -> Void)?
    private var completionStartFails = false
    private var shouldFailNextStart = false
    private var strictOwnedHintFences = false
    private var preserveExistingOwnershipFenceOnMutation = false
    private var ignoreRemoveMutation = false
    private var includeMissingDesiredServices = false
    private var shouldFailNextObservation = false
    private var authoritativeInventory = false
    private var inventoryHealth = RuntimeInventoryHealth(availability: .notConfigured)

    func setInventoryHealth(_ health: RuntimeInventoryHealth) { inventoryHealth = health }

    func useAuthoritativeInventory(_ enabled: Bool = true) { authoritativeInventory = enabled }

    init(
        capability: RuntimeCapabilitySnapshot,
        resources: [LifecycleLiveTestResource],
        imageEvidence: RuntimeLocalImageEvidence,
        stateDatabasePath: String,
        projectID: String
    ) {
        providerSnapshot = capability
        self.resources = resources
        self.imageEvidence = imageEvidence
        self.stateDatabasePath = stateDatabasePath
        self.projectID = projectID
    }

    func metadata() async -> RuntimeAdapterMetadata {
        RuntimeAdapterMetadata(
            providerID: .appleContainerCLI,
            adapterName: "LifecycleLiveTestAdapter",
            adapterVersion: "1.0.0",
            runtimeName: "container",
            runtimeVersion: "1.1.0",
            supportsMutation: true,
            capabilities: [.readOnlyObservation, .lifecycleMutation, .cleanup]
        )
    }

    func capabilities() async throws -> [RuntimeCapability] {
        [.readOnlyObservation, .lifecycleMutation, .cleanup]
    }

    func capabilitySnapshot() async throws -> RuntimeCapabilitySnapshot {
        providerSnapshot
    }

    func inventory() async throws -> RuntimeInventory {
        try inventoryObserver?()
        let snapshot = try RuntimeInventoryBuilder.build(
            machine: RuntimeInventoryMachine(
                state: .running,
                operatingSystem: "macOS 26.0",
                architecture: "arm64",
                runtimeVersion: "1.1.0",
                services: [
                    RuntimeInventoryService(
                        identifier: "container-apiserver",
                        state: .running,
                        required: true
                    )
                ]
            ),
            containers: try resources.map(container),
            images: [
                RuntimeInventoryImage(
                    runtimeID: imageEvidence.descriptorDigest,
                    descriptorDigest: imageEvidence.descriptorDigest,
                    references: [imageEvidence.reference],
                    variants: [
                        RuntimeInventoryImageVariant(
                            digest: imageEvidence.variantDigest,
                            architecture: imageEvidence.architecture,
                            operatingSystem: imageEvidence.operatingSystem
                        )
                    ],
                    labels: []
                )
            ],
            networks: [],
            volumes: []
        )
        return authoritativeInventory ? try RuntimeInventoryBuilder.markRuntimeListAuthoritative(
            snapshot, source: .appleContainerCLIRuntimeList
        ) : snapshot
    }

    func observe(desiredState: DesiredRuntimeState) async throws -> ObservedRuntimeState {
        observationDesiredStates.append(desiredState)
        if shouldFailNextObservation {
            shouldFailNextObservation = false
            throw RuntimeAdapterError.outputParseFailed(
                "Injected post-mutation observation failure."
            )
        }
        if strictOwnedHintFences {
            for hint in desiredState.ownedResourceHints {
                let candidates = resources.filter {
                    $0.resourceIdentifier == hint.resourceIdentifier
                }
                guard candidates.isEmpty ||
                        (candidates.count == 1 &&
                            candidates[0].ownership == hint.ownership) else {
                    throw RuntimeAdapterError.outputParseFailed(
                        "Runtime inventory did not match exact UUID-backed state ownership."
                    )
                }
            }
        }
        let desiredIdentities = Set(
            desiredState.services.map(\.identity) +
                desiredState.ownedResourceHints.map(\.identity)
        )
        var services: [ObservedRuntimeService] = resources.compactMap {
            resource in
            guard desiredIdentities.contains(resource.desired.identity) else {
                return nil
            }
            return ObservedRuntimeService(
                identity: resource.desired.identity,
                resourceIdentifier: resource.resourceIdentifier,
                image: resource.desired.image,
                lifecycleState: lifecycleState(resource.lifecycle),
                healthState: .notConfigured,
                ports: resource.desired.ports,
                publishedSockets: resource.desired.publishedSockets,
                mounts: resource.desired.mounts
            )
        }
        if includeMissingDesiredServices {
            for desired in desiredState.services where
                !services.contains(where: {
                    $0.identity == desired.identity
                })
            {
                services.append(
                    ObservedRuntimeService(
                        identity: desired.identity,
                        resourceIdentifier:
                            desired.identity.managedResourceIdentifier,
                        image: desired.image,
                        lifecycleState: .missing,
                        healthState: .notConfigured
                    )
                )
            }
        }
        return ObservedRuntimeState(
            projectName: desiredState.projectName,
            services: services,
            adapterMetadata: await metadata(),
            capabilitySHA256: providerSnapshot.canonicalSHA256
        )
    }

    func plan(
        desiredState: DesiredRuntimeState,
        observedState: ObservedRuntimeState
    ) async throws -> RuntimePlan {
        RuntimePlan(actions: [], capabilitySHA256: providerSnapshot.canonicalSHA256)
    }

    func logs(
        for service: ObservedRuntimeService,
        tail: Int
    ) async throws -> RuntimeLogResult {
        throw RuntimeAdapterError.capabilityUnavailable(.logStreaming)
    }

    func runtimeVersion() async throws -> String { "1.1.0" }

    func runtimeReadiness() async throws -> RuntimeReadinessReport {
        RuntimeReadinessReport(
            runtimeName: "container",
            cliVersion: "1.1.0",
            serviceState: .running,
            serviceVersion: "1.1.0",
            serviceBuild: "test"
        )
    }

    func localImageEvidence(
        for imageReference: String
    ) async throws -> RuntimeLocalImageEvidence {
        guard imageReference == imageEvidence.reference else {
            throw RuntimeAdapterError.commandFailed(
                exitStatus: 1,
                message: "image missing",
                standardError: ""
            )
        }
        return imageEvidence
    }

    func imageOperationCapabilities() async throws -> RuntimeImageOperationCapabilityContract {
        try RuntimeImageOperationCapabilityContract(
            providerID: .appleContainerCLI, capabilitySHA256: String(repeating: "e", count: 64),
            operations: RuntimeImageLifecycleOperation.allCases.map {
                RuntimeImageOperationCapability(operation: $0,
                    state: $0 == .inspect ? .available : .unavailable,
                    reason: $0 == .inspect ? .implemented : .providerUnsupported)
            }
        )
    }

    func performImageOperation(
        _ request: RuntimeImageLifecycleRequest,
        confirmation: RuntimeMutationConfirmation?,
        progress: @escaping @Sendable (RuntimeImageProgressEvent) async -> Void
    ) async throws -> RuntimeImageOperationResult {
        let capability = try await imageOperationCapabilities()
        try capability.requireAvailable(request.operation)
        guard request.capabilitySHA256 == capability.capabilitySHA256,
              request.sourceReferences == [imageEvidence.reference], confirmation == nil else {
            throw RuntimeImageLifecycleContractError.invalidResult
        }
        return try RuntimeImageOperationResult(
            operation: .inspect, operationID: request.operationID, idempotencyKey: request.idempotencyKey,
            planSHA256: request.planSHA256(), providerID: .appleContainerCLI, providerVersion: "1.1.0",
            disposition: .succeeded, images: [RuntimeImageRecord(
                digest: imageEvidence.descriptorDigest, references: [imageEvidence.reference],
                mediaType: "application/vnd.oci.image.index.v1+json", sizeBytes: 1024,
                variants: [RuntimeImageVariantRecord(digest: imageEvidence.variantDigest,
                    operatingSystem: imageEvidence.operatingSystem, architecture: imageEvidence.architecture,
                    sizeBytes: 1024)]
            )]
        )
    }

    func networkCapabilities()
        async throws -> RuntimeNetworkProviderCapabilities
    {
        .appleContainerCLI
    }

    func networkInspect(
        _ request: RuntimeNetworkInspectRequest
    ) async throws -> RuntimeNetworkOperationResult {
        throw RuntimeAdapterError.capabilityUnavailable(
            .readOnlyObservation
        )
    }

    func networkCreate(
        _ request: RuntimeNetworkCreateRequest,
        context: RuntimeMutationContext
    ) async throws -> RuntimeNetworkOperationResult {
        let project = try SQLiteStateStore(path: stateDatabasePath)
            .desiredStates.loadProject(id: projectID)
        networkCreateAttempts.append(
            LifecycleLiveNetworkCreateAttempt(
                context: context,
                project: project
            )
        )
        throw RuntimeAdapterError.commandFailed(
            exitStatus: 75,
            message: lifecycleLiveNetworkMutationBoundary,
            standardError: ""
        )
    }

    func networkAttach(
        _ request: RuntimeNetworkAttachmentRequest,
        context: RuntimeMutationContext
    ) async throws -> RuntimeNetworkOperationResult {
        throw RuntimeAdapterError.capabilityUnavailable(
            .lifecycleMutation
        )
    }

    func networkDetach(
        _ request: RuntimeNetworkAttachmentRequest,
        context: RuntimeMutationContext
    ) async throws -> RuntimeNetworkOperationResult {
        throw RuntimeAdapterError.capabilityUnavailable(
            .lifecycleMutation
        )
    }

    func networkDelete(
        _ request: RuntimeNetworkDeleteRequest,
        context: RuntimeMutationContext
    ) async throws -> RuntimeNetworkOperationResult {
        throw RuntimeAdapterError.capabilityUnavailable(
            .cleanup
        )
    }

    func execute(
        _ action: PlannedRuntimeAction,
        confirmation: RuntimeMutationConfirmation?
    ) async throws -> RuntimeEvent {
        guard confirmation?.confirmed == true,
              let context = confirmation?.context else {
            throw RuntimeAdapterError.mutationUnavailableByPolicy(
                "Missing lifecycle mutation context."
            )
        }
        let groups = try SQLiteStateStore(path: stateDatabasePath)
            .operationGroups.loadAll()
        intentChecks.append(
            groups.contains {
                $0.planHash == confirmation?.planHash &&
                    !$0.intentJSONRedacted.isEmpty &&
                    $0.intentJSONRedacted != "{}"
            }
        )
        if mutations.count == cancellationMutationIndex {
            cancellationMutationIndex = nil
            throw RuntimeAdapterError.commandCancelled(
                command: action.kind.rawValue,
                partialOutput: "",
                partialError: ""
            )
        }
        if mutationDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: mutationDelayNanoseconds)
        }
        if action.kind == .create, creationFailure {
            throw RuntimeAdapterError.commandFailed(exitStatus: 75,
                message: "injected creation failure before effect", standardError: "")
        }
        if action.kind == .start, shouldFailNextStart {
            shouldFailNextStart = false
            throw RuntimeAdapterError.commandFailed(
                exitStatus: 75,
                message: "injected candidate start failure",
                standardError: ""
            )
        }
        if action.kind == .remove, deletionFailure {
            throw RuntimeAdapterError.commandFailed(exitStatus: 75,
                message: "injected deletion failure", standardError: "")
        }
        mutations.append(action.kind)
        completionRequirements.append(action.requiresProcessCompletion)
        mutationResourceUUIDs.append(context.resourceUUID)
        switch action.kind {
        case .create:
            guard let desired = action.desiredService else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy(
                    "Create requires desired state."
                )
            }
            createdSecretValues.append(
                contentsOf: desired.environment.compactMap {
                    $0.isSensitive ? $0.value : nil
                }
            )
            resources.append(
                LifecycleLiveTestResource(
                    desired: desired,
                    resourceIdentifier: action.resourceIdentifier,
                    runtimeID: "created-\(context.resourceUUID)",
                    lifecycle: .created,
                    ownership: ownership(context)
                )
            )
        case .start:
            if action.requiresProcessCompletion {
                try updateResource(context: context) { $0.lifecycle = .exited }
                if completionStartFails {
                    throw RuntimeAdapterError.commandFailed(
                        exitStatus: 7,
                        message: "completion fixture failed",
                        standardError: "exit 7"
                    )
                }
            } else {
                try updateResource(context: context) { $0.lifecycle = .running }
            }
        case .stop:
            guard action.isDestructive else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy(
                    "Lifecycle stop must be explicitly destructive."
                )
            }
            try updateResource(context: context) { $0.lifecycle = .stopped }
        case .restart:
            try updateResource(context: context) { $0.lifecycle = .running }
        case .remove:
            if ignoreRemoveMutation {
                break
            }
            guard let index = resources.firstIndex(where: {
                $0.ownership?.resourceUUID == context.resourceUUID &&
                    $0.resourceIdentifier == action.resourceIdentifier
            }) else {
                throw RuntimeAdapterError.mutationUnavailableByPolicy(
                    "Exact owned resource is absent."
                )
            }
            resources.remove(at: index)
        case .update, .noOp:
            break
        }
        return RuntimeEvent(
            identity: action.identity,
            message: action.summary,
            resourceIdentifier: action.resourceIdentifier
        )
    }

    func replaceCapability(_ snapshot: RuntimeCapabilitySnapshot) {
        providerSnapshot = snapshot
    }

    func addUnmanagedCollision() {
        let identity = RuntimeServiceIdentity(projectName: "demo", serviceName: "api")
        resources.append(
            LifecycleLiveTestResource(
                desired: DesiredRuntimeService(
                    identity: identity,
                    image: imageEvidence.reference
                ),
                runtimeID: "unmanaged-collision",
                lifecycle: .running,
                ownership: nil
            )
        )
    }

    func snapshot() -> LifecycleLiveAdapterSnapshot {
        LifecycleLiveAdapterSnapshot(
            mutations: mutations,
            completionRequirements: completionRequirements,
            mutationResourceUUIDs: mutationResourceUUIDs,
            intentWasPresentBeforeEveryMutation: intentChecks.allSatisfy { $0 },
            createdSecretValues: createdSecretValues,
            resourceUUIDs: resources.compactMap(\.ownership?.resourceUUID).sorted(),
            networkCreateAttempts: networkCreateAttempts,
            observationDesiredStates: observationDesiredStates
        )
    }

    func seedUpdateState(
        retiredResourceUUID: String,
        candidate: DesiredRuntimeService,
        candidateResourceIdentifier: String,
        candidateOwnership: RuntimeInventoryOwnershipEvidence
    ) {
        resources.removeAll {
            $0.ownership?.resourceUUID == retiredResourceUUID
        }
        resources.append(
            LifecycleLiveTestResource(
                desired: candidate,
                resourceIdentifier: candidateResourceIdentifier,
                runtimeID: "candidate-\(candidateOwnership.resourceUUID)",
                lifecycle: .running,
                ownership: candidateOwnership
            )
        )
    }

    func seedRecoveryResource(
        desired: DesiredRuntimeService,
        resourceIdentifier: String,
        lifecycle: RuntimeInventoryLifecycleState,
        ownership: RuntimeInventoryOwnershipEvidence?
    ) {
        resources.removeAll {
            $0.ownership?.resourceUUID == ownership?.resourceUUID
        }
        resources.append(
            LifecycleLiveTestResource(
                desired: desired,
                resourceIdentifier: resourceIdentifier,
                runtimeID:
                    "recovery-\(ownership?.resourceUUID ?? resourceIdentifier)",
                lifecycle: lifecycle,
                ownership: ownership
            )
        )
    }

    func removeRuntimeResource(resourceUUID: String) {
        resources.removeAll {
            $0.ownership?.resourceUUID == resourceUUID
        }
    }

    func cancelBeforeMutation(at index: Int?) {
        cancellationMutationIndex = index
    }

    func setMutationDelayNanoseconds(_ value: UInt64) {
        mutationDelayNanoseconds = value
    }

    func setInventoryObserver(_ observer: @escaping @Sendable () throws -> Void) {
        inventoryObserver = observer
    }

    func setDeletionFailure(_ enabled: Bool) { deletionFailure = enabled }
    func setCreationFailure(_ enabled: Bool) { creationFailure = enabled }

    func setCompletionStartFailure(_ enabled: Bool) {
        completionStartFails = enabled
    }

    func failNextStart() {
        shouldFailNextStart = true
    }

    func setStrictOwnedHintFences(_ enabled: Bool) {
        strictOwnedHintFences = enabled
    }

    func setPreserveExistingOwnershipFenceOnMutation(_ enabled: Bool) {
        preserveExistingOwnershipFenceOnMutation = enabled
    }

    func setIgnoreRemoveMutation(_ enabled: Bool) {
        ignoreRemoveMutation = enabled
    }

    func setIncludeMissingDesiredServices(_ enabled: Bool) {
        includeMissingDesiredServices = enabled
    }

    func failNextObservation() {
        shouldFailNextObservation = true
    }

    private func updateResource(
        context: RuntimeMutationContext,
        change: (inout LifecycleLiveTestResource) -> Void
    ) throws {
        guard let index = resources.firstIndex(where: {
            $0.ownership?.resourceUUID == context.resourceUUID
        }) else {
            throw RuntimeAdapterError.outputParseFailed("Resource is absent.")
        }
        change(&resources[index])
        if !preserveExistingOwnershipFenceOnMutation ||
            resources[index].ownership == nil {
            resources[index].ownership = ownership(context)
        }
    }

    private func ownership(
        _ context: RuntimeMutationContext
    ) -> RuntimeInventoryOwnershipEvidence {
        RuntimeInventoryOwnershipEvidence(
            resourceUUID: context.resourceUUID,
            projectUUID: context.projectResourceUUID,
            resourceGeneration: context.resourceGeneration,
            projectGeneration: context.projectGeneration,
            providerID: context.providerID,
            providerGeneration: context.providerGeneration,
            fencingToken: context.fencingToken
        )
    }

    private func container(
        _ resource: LifecycleLiveTestResource
    ) throws -> RuntimeInventoryContainer {
        let labels: [RuntimeInventoryLabel]
        if let ownership = resource.ownership {
            let context = RuntimeMutationContext(
                providerID: ownership.providerID,
                capabilitySHA256: providerSnapshot.canonicalSHA256,
                operationID: "lifecycle-live-test-inventory",
                resourceUUID: ownership.resourceUUID,
                resourceGeneration: ownership.resourceGeneration,
                projectResourceUUID: ownership.projectUUID,
                projectGeneration: ownership.projectGeneration,
                providerGeneration: ownership.providerGeneration,
                fencingToken: ownership.fencingToken
            )
            labels = try RuntimeManagedResourceIdentity.labels(
                for: resource.desired.identity,
                resourceIdentifier: resource.resourceIdentifier,
                context: context
            ).map { RuntimeInventoryLabel(key: $0.key, value: $0.value) }
        } else {
            labels = []
        }
        return RuntimeInventoryContainer(
            runtimeID: resource.runtimeID,
            name: resource.resourceIdentifier,
            imageReference: resource.desired.image,
            lifecycle: resource.lifecycle,
            health: inventoryHealth,
            labels: labels,
            ownership: resource.ownership,
            initConfiguration: RuntimeInventoryInitConfiguration(
                executable: "/bin/service",
                arguments: [],
                environment: []
            ),
            ports: resource.desired.ports.map {
                RuntimeInventoryPort(
                    hostAddress: $0.bindAddress,
                    hostPort: $0.hostPort,
                    containerPort: $0.containerPort,
                    protocolName:
                        $0.protocolName == .tcp
                            ? .tcp
                            : .udp
                )
            },
            mounts: [],
            networks: [],
            services: []
        )
    }

    private func lifecycleState(
        _ state: RuntimeInventoryLifecycleState
    ) -> RuntimeLifecycleState {
        switch state {
        case .unknown: .unknown
        case .missing: .missing
        case .created: .created
        case .running: .running
        case .stopped: .stopped
        case .exited: .exited
        case .failed: .failed
        }
    }
}

private final class RecordingLifecycleSecretStore:
    SecretStore,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let value: String
    private var reads = 0

    init(value: String) {
        self.value = value
    }

    var readCount: Int {
        lock.withLock { reads }
    }

    func readString(reference: HostwrightSecretReference) throws -> String {
        lock.withLock {
            reads += 1
            return value
        }
    }
}

private final class FailingLifecycleSecretStore:
    SecretStore,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let diagnostic: String
    private var reads = 0

    init(diagnostic: String) {
        self.diagnostic = diagnostic
    }

    var readCount: Int {
        lock.withLock { reads }
    }

    func readString(reference: HostwrightSecretReference) throws -> String {
        lock.withLock { reads += 1 }
        throw FailingLifecycleSecretError.unavailable(diagnostic)
    }
}

private enum FailingLifecycleSecretError: Error {
    case unavailable(String)
}

final class LifecycleSchedulerAuthorityFixture: @unchecked Sendable {
    private let store: SQLiteStateStore
    private let repository: SchedulerAdmissionRepository
    private let nodeID: UUID
    private let capacity: SchedulerNodeCapacitySnapshot
    private let lock = NSLock()
    private var reservations: [UUID: SchedulerReservationRecord] = [:]

    init(store: SQLiteStateStore, projectID: String) throws {
        self.store = store
        repository = SchedulerAdmissionRepository(store: store)
        nodeID = UUID(
            uuidString: HostwrightResourceUUID.legacy(
                kind: "scheduler-test-node",
                identifier: projectID
            )
        )!
        capacity = try SchedulerNodeCapacitySnapshot(
            nodeID: nodeID,
            capacity: ResourceVector([
                "cpu": 64,
                "memory": 64 * 1_024 * 1_024 * 1_024,
                "disk": 1_024 * 1_024 * 1_024 * 1_024,
                "io": 1_024 * 1_024 * 1_024,
                "network": 1_024 * 1_024 * 1_024,
                "process": 4_096
            ]),
            generation: 1,
            observedAt: "2026-08-05T00:00:00Z"
        )
        try repository.recordNodeCapacity(snapshot: capacity)
    }

    var validator: LifecycleSchedulerAuthorityValidator {
        { [self] manifest, compiled, preparation, _ in
            try validate(
                manifest: manifest,
                compiled: compiled,
                preparation: preparation
            )
        }
    }

    private func validate(
        manifest: HostwrightManifest,
        compiled: LifecycleCompiledCommand,
        preparation: LifecycleCommandPreparation
    ) throws {
        let admissions = try ManifestSchedulerAdmissionBridge.map(
            manifest: manifest,
            subjectID: "owner"
        )
        guard !admissions.isEmpty,
              Set(admissions.map(\.workloadID)).count == admissions.count else {
            throw SchedulerAdmissionError.stateInvariant(
                "test-authority-workload-id-collision"
            )
        }
        let configDigest = preparation.capabilitySHA256
        let profileDigest = String(repeating: "0", count: 64)
        let lifecyclePlanDigest = compiled.plan.planSHA256
        let projectUUID = preparation.projectResourceUUID

        // The durable scheduler decision has a foreign-key binding to the
        // project's resource identity.  Lifecycle preparation may legitimately
        // run before the first desired-state snapshot exists, so seed only that
        // missing parent here; existing lifecycle history remains authoritative.
        if (try? store.desiredStates.loadProject(id: preparation.projectID)) == nil {
            try store.desiredStates.saveManifestSnapshot(
                projectID: preparation.projectID,
                manifestPath: nil,
                manifestHash: preparation.manifestSHA256,
                desiredGeneration: max(preparation.providerGeneration, 1),
                manifest: manifest,
                timestamp: "2026-08-05T00:00:00Z",
                mutationProvider: preparation.providerID.rawValue,
                projectResourceUUID: projectUUID
            )
        }

        lock.lock()
        defer { lock.unlock() }
        for previous in reservations.values
            where previous.status.reservesCapacity &&
                previous.lifecyclePlanDigest != lifecyclePlanDigest {
            _ = try repository.release(
                reservationID: previous.reservationID,
                expectedToken: previous.fencingToken,
                evidence: .verifiedRuntimeAbsence(
                    evidenceDigest: String(repeating: "e", count: 64),
                    verifiedAt: "2026-08-05T00:00:10Z"
                )
            )
        }

        let architecture = admissions.first?.workload.requirements
            .requiredArchitectures.first ?? "arm64"
        let node = try SchedulerNode(
            snapshot: try NodePlacementSnapshot(
                nodeID: nodeID,
                capacity: capacity.capacity,
                allocation: .zero,
                architecture: architecture,
                runtime: "linux-vm",
                provider: "provider-a"
            )
        )
        let engineDecision = try SchedulerEngine().plan(
            try SchedulerEngineInput(
                pendingWorkloads: admissions.map(\.workload),
                nodes: [node]
            )
        )
        // The pure engine ID is scoped to placement inputs.  Durable lifecycle
        // admission also binds the lifecycle-plan digest, so derive the
        // persisted decision lineage from both and keep exact replay stable
        // without conflating incompatible lifecycle plans.
        let decisionID = UUID(
            uuidString: HostwrightResourceUUID.legacy(
                kind: "scheduler-decision",
                identifier: "\(engineDecision.decisionID.uuidString):\(lifecyclePlanDigest)"
            )
        )!
        let decision = try SchedulerDecision(
            decisionID: decisionID,
            inputDigest: engineDecision.inputDigest,
            orderedWorkloadIDs: engineDecision.orderedWorkloadIDs,
            workloadDecisions: engineDecision.workloadDecisions,
            snapshotQuality: engineDecision.snapshotQuality
        )
        let inputDigest = decision.inputDigest
        let decisionBindings = try admissions.map { admission in
            guard let workloadDecision = decision.workloadDecisions.first(
                where: { $0.workloadID == admission.workloadID }
            ), let chosenNodeID = workloadDecision.chosenNodeID else {
                throw SchedulerAdmissionError.stateInvariant(
                    "test-authority-no-placement"
                )
            }
            return try SchedulerDecisionWorkloadBinding(
                workloadID: admission.workloadID,
                nodeID: chosenNodeID,
                resources: admission.workload.request,
                capacityDigest: capacity.capacityDigest,
                capacityGeneration: capacity.generation,
                ownerSubjectID: "owner",
                projectUUID: projectUUID
            )
        }
        _ = try repository.recordDecisionArtifact(
            decision: decision,
            workloadBindings: decisionBindings,
            projectUUID: projectUUID,
            configDigest: configDigest,
            profileDigest: profileDigest,
            lifecyclePlanDigest: lifecyclePlanDigest,
            createdAt: "2026-08-05T00:00:00Z",
            updatedAt: "2026-08-05T00:00:00Z"
        )
        let authority = try SchedulerAdmissionAuthority(
            nodeCapacityDigest: capacity.capacityDigest,
            nodeCapacityGeneration: capacity.generation,
            inputDigest: inputDigest,
            configDigest: configDigest,
            profileDigest: profileDigest,
            lifecyclePlanDigest: lifecyclePlanDigest,
            expectedNodeEpoch: 1
        )
        for admission in admissions {
            let workloadID = admission.workloadID
            let binding = try SchedulerAdmissionBinding(
                decisionID: decisionID,
                workloadID: workloadID,
                nodeID: nodeID,
                resources: admission.workload.request,
                nodeCapacityDigest: capacity.capacityDigest,
                nodeCapacityGeneration: capacity.generation,
                inputDigest: inputDigest,
                configDigest: configDigest,
                profileDigest: profileDigest,
                lifecyclePlanDigest: lifecyclePlanDigest,
                ownerSubjectID: "owner",
                projectUUID: projectUUID,
                createdAt: "2026-08-05T00:00:00Z",
                expiresAt: "2026-08-05T00:04:00Z"
            )
            let reservation = try repository.reserve(
                binding: binding,
                authority: authority
            )
            let committed = try repository.commit(
                reservationID: reservation.reservationID,
                expectedToken: reservation.fencingToken,
                updatedAt: "2026-08-05T00:00:01Z"
            )
            guard committed.status == .committed,
                  committed.decisionID == decisionID,
                  committed.workloadID == workloadID,
                  committed.nodeID == nodeID,
                  committed.resources == admission.workload.request,
                  committed.capacityDigest == capacity.capacityDigest,
                  committed.capacityGeneration == capacity.generation,
                  committed.inputDigest == inputDigest,
                  committed.configDigest == configDigest,
                  committed.profileDigest == profileDigest,
                  committed.lifecyclePlanDigest == lifecyclePlanDigest,
                  committed.ownerSubjectID == "owner",
                  committed.projectUUID == projectUUID else {
                throw SchedulerAdmissionError.stateInvariant(
                    "test-authority-binding-mismatch"
                )
            }
            reservations[workloadID] = committed
        }
    }
}

struct LifecycleLiveDriverFixture {
    let directory: URL
    let manifestPath: String
    let databasePath: String
    let projectID = "project-demo"
    let store: SQLiteStateStore
    let adapter: LifecycleLiveTestAdapter
    let environment: CLIEnvironment
    let manifestSource: LifecycleMutableManifestSource
    let schedulerAuthority: LifecycleSchedulerAuthorityFixture

    var recoveryActivationValidator: @Sendable (LifecyclePlan, LifecyclePlanNode) throws -> Void {
        { plan, node in
            guard plan.projectID == "project-demo", plan.providerID == .appleContainerCLI,
                  plan.nodes.contains(where: {
                      $0.resourceUUID == node.resourceUUID && $0.resourceGeneration == node.resourceGeneration
                  }) else {
                throw SchedulerAdmissionError.invalidBinding(field: "fixture-recovery-authority")
            }
        }
    }

    func localSchedulerEnvironment(
        capacity: ResourceVector? = nil,
        labels: [String: String] = [:],
        pressurePosture: SchedulerPressurePosture = .nominal,
        pressureReason: SchedulerHostPressureReasonCode = .allowed,
        energy: SchedulerEnergyPosture = .balanced,
        nodeID: UUID = UUID(uuidString: "00000000-0000-0000-0000-000000009002")!
    ) throws -> CLIEnvironment {
        let store = self.store
        let snapshot = try store.schedulerAdmissions.recordNodeCapacity(snapshot: SchedulerNodeCapacitySnapshot(
            nodeID: nodeID, capacity: capacity ?? ResourceVector(["cpu": 4, "memory": 4_294_967_296]),
            generation: 1, observedAt: ISO8601DateFormatter().string(from: Date())
        ))
        var result = environment
        result.lifecycleScheduler = LifecycleSchedulerContext(subjectID: "owner") {
            let now = Date()
            let old = try store.schedulerAdmissions.hostPressure(nodeID: nodeID)
            let pressureRecord = try store.schedulerAdmissions.recordHostPressure(record: SchedulerHostPressureRecord(
                nodeID: nodeID, posture: SchedulerHostPosture(pressure: pressurePosture, energy: energy), generation: (old?.generation ?? 0) + 1,
                observedAt: ISO8601DateFormatter().string(from: Date(
                    timeIntervalSince1970: floor(now.timeIntervalSince1970)
                )), evidenceDigest: String(repeating: "a", count: 64),
                policyState: SchedulerHostPressurePolicyState(
                    version: 1, reasonCodes: [pressureReason], nextHysteresisState: SchedulerHostPressureHysteresisState(
                        posture: pressurePosture == .nominal ? .allowed : (pressurePosture == .elevated ? .deweighted : .blocked),
                        consecutiveClearObservations: 0, version: 1
                    )
                )
            ))
            return LifecycleSchedulerHostSnapshot(
                capacity: snapshot, pressure: pressureRecord, configDigest: String(repeating: "c", count: 64),
                profileDigest: String(repeating: "d", count: 64), labels: labels, observedAt: now
            )
        }
        return result
    }

    init(
        directory: URL,
        secretStore: (any SecretStore)?,
        includesSecret: Bool,
        unmanagedCollision: Bool,
        existingManagedResource: Bool,
        manifestOverride: String?
    ) throws {
        self.directory = directory
        manifestPath = directory.appendingPathComponent("hostwright.yaml").path
        databasePath = directory.appendingPathComponent("state.sqlite").path
        store = SQLiteStateStore(path: databasePath)
        try store.migrate()
        try store.controlIdentities.bootstrap(
            ControlPeerIdentityRecord(
                subjectID: "owner",
                userID: 501,
                codeIdentity: CodeIdentity(
                    teamIdentifier: "993YC3JY4Q",
                    signingIdentifier: "hostwright.lifecycle.tests",
                    codeDirectoryHash: String(repeating: "a", count: 40),
                    validationMode: .installedRequirement
                ),
                declaredBySubjectID: "owner",
                declaredAt: "2026-08-05T00:00:00Z",
                updatedAt: "2026-08-05T00:00:00Z"
            )
        )
        schedulerAuthority = try LifecycleSchedulerAuthorityFixture(
            store: store,
            projectID: projectID
        )

        let image = "registry.example/api@sha256:\(String(repeating: "a", count: 64))"
        let manifest: String
        if let manifestOverride {
            manifest = manifestOverride
        } else if includesSecret {
            manifest = """
            version: 3
            project: demo
            imagePolicy: require-digest
            services:
              api:
                image: \(image)
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}
                secretEnv:
                  API_TOKEN: keychain://hostwright.tests/api-token

            """
        } else {
            manifest = """
            version: 3
            project: demo
            imagePolicy: require-digest
            services:
              api:
                image: \(image)
                resources:
                  requests: {cpus: 1, memory: 512MiB}
                  limits: {cpus: 1, memory: 512MiB}

            """
        }
        let manifestSource = LifecycleMutableManifestSource(manifest)
        self.manifestSource = manifestSource

        var resources: [LifecycleLiveTestResource] = []
        if existingManagedResource {
            let parsed = try ManifestValidator.validated(manifest)
            try store.desiredStates.saveManifestSnapshot(
                projectID: projectID,
                manifestPath: manifestPath,
                manifestHash: String(repeating: "a", count: 64),
                desiredGeneration: 1,
                manifest: parsed,
                timestamp: "2026-07-23T12:00:00Z",
                mutationProvider: RuntimeProviderID.appleContainerCLI.rawValue
            )
            let project = try store.desiredStates.loadProject(id: projectID)
            let identity = RuntimeServiceIdentity(
                projectName: "demo",
                serviceName: "api"
            )
            let target = try addOwnership(
                store: store,
                id: "ownership-api",
                projectID: projectID,
                serviceName: "api",
                resourceIdentifier: identity.managedResourceIdentifier,
                resourceUUID: HostwrightResourceUUID.legacy(
                    kind: "service",
                    identifier: identity.displayName
                ),
                projectResourceUUID: project.resourceUUID,
                fencingToken: HostwrightResourceUUID.legacy(
                    kind: "resource-fence",
                    identifier: identity.displayName
                )
            )
            resources.append(
                LifecycleLiveTestResource(
                    desired: DesiredRuntimeService(identity: identity, image: image),
                    runtimeID: "managed-api",
                    lifecycle: .running,
                    ownership: target
                )
            )

            let sentinelIdentity = RuntimeServiceIdentity(
                projectName: "sentinel",
                serviceName: "keep"
            )
            let sentinel = try addOwnership(
                store: store,
                id: "ownership-sentinel",
                projectID: projectID,
                serviceName: "keep",
                resourceIdentifier: sentinelIdentity.managedResourceIdentifier,
                resourceUUID: HostwrightResourceUUID.legacy(
                    kind: "service",
                    identifier: sentinelIdentity.displayName
                ),
                projectResourceUUID: project.resourceUUID,
                fencingToken: HostwrightResourceUUID.legacy(
                    kind: "resource-fence",
                    identifier: sentinelIdentity.displayName
                )
            )
            resources.append(
                LifecycleLiveTestResource(
                    desired: DesiredRuntimeService(
                        identity: sentinelIdentity,
                        image: image
                    ),
                    runtimeID: "sentinel-keep",
                    lifecycle: .running,
                    ownership: sentinel
                )
            )
        } else if unmanagedCollision {
            let identity = RuntimeServiceIdentity(
                projectName: "demo",
                serviceName: "api"
            )
            resources.append(
                LifecycleLiveTestResource(
                    desired: DesiredRuntimeService(identity: identity, image: image),
                    runtimeID: "unmanaged-collision",
                    lifecycle: .running,
                    ownership: nil
                )
            )
        }

        let imageEvidence = RuntimeLocalImageEvidence(
            reference: image,
            descriptorDigest: "sha256:\(String(repeating: "a", count: 64))",
            variantDigest: "sha256:\(String(repeating: "c", count: 64))",
            architecture: "arm64",
            operatingSystem: "linux"
        )
        adapter = LifecycleLiveTestAdapter(
            capability: lifecycleLiveCapability(build: "25F90"),
            resources: resources,
            imageEvidence: imageEvidence,
            stateDatabasePath: databasePath,
            projectID: projectID
        )
        let resolution = try HostwrightLocalPathResolver.resolve(
            explicitStateDatabasePath: databasePath,
            homeDirectory: directory.path,
            environment: [:]
        )
        let adapter = adapter
        let manifestFilePath = manifestPath
        environment = CLIEnvironment(
            fileExists: { $0 == manifestFilePath },
            readTextFile: { path in
                guard path == manifestFilePath else {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                return manifestSource.value
            },
            writeTextFile: { _, _ in },
            executablePath: { _ in nil },
            localPathResolution: { _ in resolution },
            runtimeAdapter: { adapter },
            runtimeAdapterForProvider: { providerID in
                guard providerID == .appleContainerCLI else {
                    throw RuntimeProviderSelectionError.providerUnavailable(providerID)
                }
                return adapter
            },
            networkProviderForProvider: { providerID in
                guard providerID == .appleContainerCLI else {
                    throw RuntimeProviderSelectionError.providerUnavailable(providerID)
                }
                return adapter
            },
            runtimeProviderProbes: {
                [
                    .available(try! await adapter.capabilitySnapshot()),
                    .unavailable(
                        .appleContainerization,
                        reason: .helperHandshakeUnavailable
                    )
                ]
            },
            secretStore: {
                secretStore ?? UnavailableKeychainSecretStore()
            },
            swiftVersion: { "Swift test" },
            platformSnapshot: {
                PlatformSnapshot(macOSMajorVersion: 26, architecture: "arm64")
            },
            operatingSystemDescription: { "macOS 26.0" },
            doctorSystemSnapshot: { .unavailable() }
        )
    }

    func options(
        command: LifecycleCommandKind,
        dryRun: Bool,
        confirmation: String? = nil
    ) -> LifecycleCLIOptions {
        LifecycleCLIOptions(
            command: command,
            manifestPath: manifestPath,
            stateDatabasePath: databasePath,
            confirmationPlanSHA256: confirmation,
            dryRun: dryRun,
            runtimeProvider: .appleCLI,
            timeoutSeconds: 60,
            parallelism: 2,
            output: .json
        )
    }

    func driver(options: LifecycleCLIOptions) -> LifecycleLiveDriver {
        LifecycleLiveDriver(
            environment: environment,
            options: options,
            schedulerAuthorityValidator: schedulerAuthority.validator
        )
    }

    func adapterSnapshot() throws -> LifecycleLiveAdapterSnapshot {
        try wait { await adapter.snapshot() }
    }

    func wait<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) throws -> T {
        try hostwrightWaitForAsync(operation)
    }

    func stateBytesContain(_ text: String) throws -> Bool {
        let needle = Data(text.utf8)
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: databasePath + suffix)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if try Data(contentsOf: url).range(of: needle) != nil {
                return true
            }
        }
        return false
    }
}

final class LifecycleMutableManifestSource: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String

    init(_ text: String) {
        self.text = text
    }

    var value: String {
        lock.withLock { text }
    }

    func replace(_ value: String) {
        lock.withLock { text = value }
    }
}

private let completedDependencyManifest = """
version: 3
project: demo
imagePolicy: require-digest
services:
  prepare:
    image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    resources:
      requests: {cpus: 1, memory: 512MiB}
      limits: {cpus: 1, memory: 512MiB}
    command: ["/bin/true"]
  worker:
    image: registry.example/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    resources:
      requests: {cpus: 1, memory: 512MiB}
      limits: {cpus: 1, memory: 512MiB}
    dependsOn:
      prepare: completed

"""

private let lifecycleLiveNetworkMutationBoundary =
    "Lifecycle live test stopped after persisted network intent."

private func runConfirmedUp(
    _ fixture: LifecycleLiveDriverFixture
) throws -> CLIRunResult {
    let plan = try reviewedPlan(fixture, command: .up)
    let confirmed = fixture.options(
        command: .up,
        dryRun: false,
        confirmation: plan.planSHA256
    )
    return LifecycleCommandRunner(
        options: confirmed,
        driver: fixture.driver(options: confirmed)
    ).run()
}

private func reviewedPlan(
    _ fixture: LifecycleLiveDriverFixture,
    command: LifecycleCommandKind
) throws -> LifecyclePlan {
    let options = fixture.options(command: command, dryRun: true)
    let result = LifecycleCommandRunner(
        options: options,
        driver: fixture.driver(options: options)
    ).run()
    guard result.exitCode == 0 else {
        throw LifecycleCommandRunnerError.invalidInput(
            result.standardError
        )
    }
    return try JSONDecoder().decode(
        LifecyclePlan.self,
        from: Data(result.standardOutput.utf8)
    )
}

func withFixture(
    secretStore: (any SecretStore)? = nil,
    includesSecret: Bool = false,
    unmanagedCollision: Bool = false,
    existingManagedResource: Bool = false,
    manifestOverride: String? = nil,
    _ body: (LifecycleLiveDriverFixture) throws -> Void
) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "hostwright-lifecycle-live-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(
        try LifecycleLiveDriverFixture(
            directory: directory,
            secretStore: secretStore,
            includesSecret: includesSecret,
            unmanagedCollision: unmanagedCollision,
            existingManagedResource: existingManagedResource,
            manifestOverride: manifestOverride
        )
    )
}

private func addOwnership(
    store: SQLiteStateStore,
    id: String,
    projectID: String,
    serviceName: String,
    resourceIdentifier: String,
    resourceUUID: String,
    projectResourceUUID: String,
    fencingToken: String
) throws -> RuntimeInventoryOwnershipEvidence {
    let record = OwnershipRecord(
        id: id,
        resourceIdentifier: resourceIdentifier,
        resourceType: "container",
        projectID: projectID,
        serviceName: serviceName,
        runtimeAdapter: RuntimeProviderID.appleContainerCLI.rawValue,
        createdAt: "2026-07-23T12:00:00Z",
        observedAt: "2026-07-23T12:00:00Z",
        cleanupEligible: true,
        metadataJSONRedacted: "{}",
        identityVersion: RuntimeManagedResourceIdentity.currentVersion,
        resourceUUID: resourceUUID,
        resourceGeneration: 1,
        projectResourceUUID: projectResourceUUID,
        projectGeneration: 1,
        providerGeneration: 1,
        fencingToken: fencingToken
    )
    try store.ownership.upsert(record)
    return RuntimeInventoryOwnershipEvidence(
        resourceUUID: resourceUUID,
        projectUUID: projectResourceUUID,
        resourceGeneration: 1,
        projectGeneration: 1,
        providerID: .appleContainerCLI,
        providerGeneration: 1,
        fencingToken: fencingToken
    )
}

func lifecycleLiveCapability(
    build: String
) -> RuntimeCapabilitySnapshot {
    RuntimeCapabilitySnapshot(
        descriptor: RuntimeProviderDescriptor(
            providerID: .appleContainerCLI,
            components: [
                RuntimeProviderComponent(
                    identifier: .appleContainerCLI,
                    version: "1.1.0",
                    build: "109",
                    fingerprint: "099d8db0"
                ),
                RuntimeProviderComponent(
                    identifier: .appleContainerAPIService,
                    version: "1.1.0",
                    build: "109",
                    fingerprint: "099d8db0"
                )
            ],
            minimumMacOSVersion: RuntimeProviderCapabilityContract.minimumMacOSVersion,
            supportedArchitectures: [.arm64]
        ),
        host: RuntimeProviderHostPlatform(
            macOSVersion: RuntimeProviderMacOSVersion(
                major: 26,
                minor: 0,
                patch: 0
            ),
            macOSBuild: build,
            architecture: .arm64
        ),
        features: RuntimeProviderFeature.knownValues.map {
            RuntimeProviderFeatureStatus(
                feature: $0,
                state: .available,
                reason: .implemented
            )
        }
    )
}
