import Foundation
import HostwrightReconciler
import HostwrightRuntime
import HostwrightScheduler
import HostwrightState
import XCTest
@testable import HostwrightCLI

final class LifecycleSchedulerEffectFreshnessTests: XCTestCase {
    func testHeartbeatBetweenCreateAndStartDoesNotDuplicateEffects() throws {
        try withFixture { fixture in
            try fixture.wait {
                await fixture.adapter.useAuthoritativeInventory()
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
            }
            var environment = try fixture.localSchedulerEnvironment()
            let source = try XCTUnwrap(environment.lifecycleScheduler)
            let store = fixture.store
            let heartbeat = OneShotHeartbeat()
            environment.lifecycleScheduler = LifecycleSchedulerContext(subjectID: source.subjectID) {
                let snapshot = try source.refresh()
                if try store.operationGroupSteps.loadAll().contains(where: {
                    $0.direction == .forward && $0.status == .succeeded && $0.plannedActionType == "create"
                }), heartbeat.claim() {
                    _ = try source.refresh()
                }
                return snapshot
            }
            let preview = fixture.options(command: .up, dryRun: true)
            let driver = LifecycleLiveDriver(environment: environment, options: preview)
            let preparation = try driver.prepare(options: preview)
            let compiled = try LifecycleCommandPlanCompiler().compile(options: preview, preparation: preparation)
            let options = fixture.options(command: .up, dryRun: false, confirmation: compiled.plan.planSHA256)
            _ = try driver.execute(compiled: compiled, preparation: preparation, options: options)
            XCTAssertTrue(heartbeat.fired)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [.create, .start])
        }
    }

    func testHeartbeatBetweenTwoReplicaStartsDoesNotDuplicateEffects() throws {
        try withFixture { fixture in
            fixture.manifestSource.replace(fixture.manifestSource.value + "    replicas: 2\n")
            try fixture.wait {
                await fixture.adapter.useAuthoritativeInventory()
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
            }
            var environment = try fixture.localSchedulerEnvironment()
            let source = try XCTUnwrap(environment.lifecycleScheduler)
            let store = fixture.store
            let heartbeat = OneShotHeartbeat()
            environment.lifecycleScheduler = LifecycleSchedulerContext(subjectID: source.subjectID) {
                let snapshot = try source.refresh()
                if try store.operationGroupSteps.loadAll().contains(where: {
                    $0.direction == .forward && $0.status == .succeeded && $0.plannedActionType == "start"
                }), heartbeat.claim() {
                    _ = try source.refresh()
                }
                return snapshot
            }
            func serialOptions(confirmation: String? = nil) -> LifecycleCLIOptions {
                let base = fixture.options(command: .up, dryRun: confirmation == nil)
                return LifecycleCLIOptions(
                    command: .up, manifestPath: base.manifestPath, stateDatabasePath: base.stateDatabasePath,
                    confirmationPlanSHA256: confirmation, dryRun: confirmation == nil,
                    runtimeProvider: .appleCLI, timeoutSeconds: 60, parallelism: 1, output: .json
                )
            }
            let preview = serialOptions()
            let driver = LifecycleLiveDriver(environment: environment, options: preview)
            let preparation = try driver.prepare(options: preview)
            let compiled = try LifecycleCommandPlanCompiler().compile(options: preview, preparation: preparation)
            let options = serialOptions(confirmation: compiled.plan.planSHA256)
            _ = try driver.execute(compiled: compiled, preparation: preparation, options: options)
            let failures = try store.operationGroupSteps.loadAll().filter {
                $0.direction == .forward && $0.status == .failed
            }
            XCTAssertTrue(failures.isEmpty, failures.compactMap(\.lastErrorRedacted).joined(separator: ", "))
            XCTAssertTrue(heartbeat.fired)
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, [.create, .create, .start, .start])
        }
    }

    func testHeartbeatSupersedingEquivalentPressureIsRefreshedBeforeAdmission() throws {
        try withFixture { fixture in
            let source = try XCTUnwrap(fixture.localSchedulerEnvironment().lifecycleScheduler)
            let first = try source.refresh()
            let heartbeat = try source.refresh()
            let context = LifecycleSchedulerContext(subjectID: source.subjectID) {
                first
            }
            XCTAssertThrowsError(try LifecycleSchedulerSession.validatedSnapshot(context: context, store: fixture.store))
            let samples = PressureSamples([first, heartbeat])
            let raced = LifecycleSchedulerContext(subjectID: source.subjectID) { try samples.take() }
            let accepted = try LifecycleSchedulerSession.validatedSnapshot(context: raced, store: fixture.store)
            XCTAssertEqual(accepted.pressure, heartbeat.pressure)
            XCTAssertEqual(samples.calls, 2)
        }
    }

    func testHeartbeatChangingPressurePolicyIsNotRetried() throws {
        try withFixture { fixture in
            let source = try XCTUnwrap(fixture.localSchedulerEnvironment().lifecycleScheduler)
            let first = try source.refresh()
            _ = try fixture.store.schedulerAdmissions.recordHostPressure(record: SchedulerHostPressureRecord(
                nodeID: first.capacity.nodeID, posture: SchedulerHostPosture(pressure: .critical, energy: .balanced),
                generation: first.pressure.generation + 1, observedAt: first.pressure.observedAt,
                evidenceDigest: String(repeating: "b", count: 64),
                policyState: SchedulerHostPressurePolicyState(
                    version: 1, reasonCodes: [.diskCritical], nextHysteresisState: SchedulerHostPressureHysteresisState(
                        posture: .blocked, consecutiveClearObservations: 0, version: 1
                    )
                )
            ))
            let samples = PressureSamples([first])
            let raced = LifecycleSchedulerContext(subjectID: source.subjectID) { try samples.take() }
            XCTAssertThrowsError(try LifecycleSchedulerSession.validatedSnapshot(context: raced, store: fixture.store)) {
                XCTAssertEqual($0 as? SchedulerAdmissionError, .staleInput(field: "lifecycle-host-authority"))
            }
            XCTAssertEqual(samples.calls, 1)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
        }
    }

    func testChangedProfileDuringPressureRefreshIsRejected() throws {
        try withFixture { fixture in
            let source = try XCTUnwrap(fixture.localSchedulerEnvironment().lifecycleScheduler)
            let first = try source.refresh()
            let next = try source.refresh()
            let changed = LifecycleSchedulerHostSnapshot(
                capacity: next.capacity, pressure: next.pressure, configDigest: next.configDigest,
                profileDigest: String(repeating: "e", count: 64), labels: next.labels, observedAt: next.observedAt
            )
            let samples = PressureSamples([first, changed])
            let raced = LifecycleSchedulerContext(subjectID: source.subjectID) { try samples.take() }
            XCTAssertThrowsError(try LifecycleSchedulerSession.validatedSnapshot(context: raced, store: fixture.store)) {
                XCTAssertEqual($0 as? SchedulerAdmissionError, .staleInput(field: "lifecycle-host-authority"))
            }
            XCTAssertEqual(samples.calls, 2)
        }
    }

    func testRepeatedPressureRaceStopsAfterOneRefresh() throws {
        try withFixture { fixture in
            let source = try XCTUnwrap(fixture.localSchedulerEnvironment().lifecycleScheduler)
            let samples = try PressureSamples([source.refresh(), source.refresh(), source.refresh()])
            let raced = LifecycleSchedulerContext(subjectID: source.subjectID) { try samples.take() }
            XCTAssertThrowsError(try LifecycleSchedulerSession.validatedSnapshot(context: raced, store: fixture.store)) {
                XCTAssertEqual($0 as? SchedulerAdmissionError, .staleInput(field: "lifecycle-host-authority"))
            }
            XCTAssertEqual(samples.calls, 2)
            XCTAssertTrue(try fixture.adapterSnapshot().mutations.isEmpty)
        }
    }

    func testPressureExpiringAfterCreatePreflightPreventsProviderMutation() throws {
        try assertRejectedAfterPreflight(command: .up, expectedMutations: [])
    }

    func testPressureExpiringAfterStartPreflightAllowsExactCompensatingDeletion() throws {
        try assertRejectedAfterPreflight(
            command: .up, afterCompletedAction: .create, expectedMutations: [.create, .remove]
        )
    }

    func testPressureExpiringAfterRestartPreflightPreventsRestart() throws {
        try assertRejectedAfterPreflight(command: .restart, afterCompletedAction: .stop, expectedMutations: [.stop])
    }

    private func assertRejectedAfterPreflight(
        command: LifecycleCommandKind,
        afterCompletedAction: LifecyclePlanAction? = nil,
        expectedMutations: [PlannedRuntimeActionKind]
    ) throws {
        try withFixture(existingManagedResource: command == .restart) { fixture in
            try fixture.wait {
                await fixture.adapter.useAuthoritativeInventory()
                await fixture.adapter.setPreserveExistingOwnershipFenceOnMutation(true)
            }
            var environment = try fixture.localSchedulerEnvironment()
            let original = try XCTUnwrap(environment.lifecycleScheduler)
            let authority = EffectFreshnessAuthority()
            let store = fixture.store
            try fixture.wait {
                await fixture.adapter.setInventoryObserver {
                    if let afterCompletedAction {
                        guard try store.operationGroupSteps.loadAll().contains(where: {
                            $0.direction == .forward && $0.status == .succeeded &&
                                $0.plannedActionType == afterCompletedAction.rawValue
                        }) else { return }
                    }
                    authority.expireAfterAdmission()
                }
            }
            environment.lifecycleScheduler = LifecycleSchedulerContext(subjectID: original.subjectID) {
                let snapshot = try original.refresh()
                let expired = authority.refresh()
                return LifecycleSchedulerHostSnapshot(
                    capacity: snapshot.capacity,
                    pressure: snapshot.pressure,
                    configDigest: snapshot.configDigest,
                    profileDigest: snapshot.profileDigest,
                    labels: snapshot.labels,
                    observedAt: expired ? Date().addingTimeInterval(-60) : snapshot.observedAt
                )
            }
            let preview = fixture.options(command: command, dryRun: true)
            let previewResult = LifecycleCommandRunner(
                options: preview,
                driver: LifecycleLiveDriver(environment: environment, options: preview)
            ).run()
            XCTAssertEqual(previewResult.exitCode, 0, previewResult.standardError)
            let plan = try JSONDecoder().decode(
                LifecyclePlan.self, from: Data(previewResult.standardOutput.utf8)
            )
            let confirmed = fixture.options(command: command, dryRun: false, confirmation: plan.planSHA256)
            let result = LifecycleCommandRunner(
                options: confirmed,
                driver: LifecycleLiveDriver(environment: environment, options: confirmed)
            ).run()
            XCTAssertNotEqual(result.exitCode, 0)
            XCTAssertTrue(authority.didExpire, "Authority must expire during provider inventory preflight.")
            XCTAssertEqual(try fixture.adapterSnapshot().mutations, expectedMutations, result.standardError)
            XCTAssertTrue(try fixture.store.schedulerAdmissions.activeReservations().isEmpty)
            if command == .up {
                XCTAssertTrue(try fixture.wait { try await fixture.adapter.inventory() }.containers.isEmpty)
            }
        }
    }
}

private final class EffectFreshnessAuthority: @unchecked Sendable {
    private let lock = NSLock()
    private var admitted = false
    private var expired = false

    var didExpire: Bool { lock.withLock { expired } }

    func refresh() -> Bool {
        lock.withLock {
            admitted = true
            return expired
        }
    }

    func expireAfterAdmission() {
        lock.withLock { if admitted { expired = true } }
    }
}

private final class PressureSamples: @unchecked Sendable {
    private let lock = NSLock()
    private let samples: [LifecycleSchedulerHostSnapshot]
    private var index = 0
    init(_ samples: [LifecycleSchedulerHostSnapshot]) { self.samples = samples }
    var calls: Int { lock.withLock { index } }
    func take() throws -> LifecycleSchedulerHostSnapshot {
        try lock.withLock {
            let value = try XCTUnwrap(samples.indices.contains(index) ? samples[index] : nil)
            index += 1
            return value
        }
    }
}

private final class OneShotHeartbeat: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    var fired: Bool { lock.withLock { used } }
    func claim() -> Bool {
        lock.withLock {
            guard !used else { return false }
            used = true
            return true
        }
    }
}
